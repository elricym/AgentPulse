import XCTest
@testable import AgentPulse

/// Uses the real `codex`, its sign-in and a few small turns: PULSE_LIVE_CODEX=<model> swift test --filter MasterCodexLiveTests
/// Everything Pulse asks for is answered here, so nothing reaches a session. It leaves one conversation in Codex's history,
/// which Codex does not list. The last line of output says where it is.
final class MasterCodexLiveTests: XCTestCase {
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var items = [String]()
        func add(_ item: String) { lock.withLock { items.append(item) } }
        var all: [String] { lock.withLock { items } }
    }

    func testOneConversationAcrossBothWaysOfRunningCodex() throws {
        guard let model = ProcessInfo.processInfo.environment["PULSE_LIVE_CODEX"] else { throw XCTSkip("Set PULSE_LIVE_CODEX to a model") }
        let folder = URL(fileURLWithPath: "/tmp/pulse-live-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = MasterDatabase(baseDir: folder), calls = Calls()
        let server = MasterSocketServer(socketPath: folder.appendingPathComponent("s").path, handler: { _ in HookGateResponse(action: "noop", reason: nil, ruleSource: "test", shadowOnly: true) },
            controlHandler: { request, _ in
                calls.add(request.command)
                return MasterControlResponse(ok: true, status: "executed", message: "Done.", approvalId: nil,
                                             payloadJSON: request.command == "get_state" ? #"{"autonomyLevel":3,"activeSessions":[]}"# : nil)
            })
        XCTAssertTrue(server.start())
        defer { server.stop() }
        let script = MasterMCPServer.ensureInstalled(in: folder)
        database.prepareMasterWorkspace(mcpScriptPath: script, socketPath: server.socketPath, controlToken: server.controlToken, chatToken: server.chatToken)
        let brain = LocalCLIBrain()
        var session: String?
        func turn(_ prompt: String, _ name: String) throws -> String {
            let began = Date()
            let output = brain.runPersistentMasterTurn(input: .init(promptBody: prompt, workspaceDir: database.masterWorkspaceURL.path, mcpScriptPath: script,
                socketPath: server.socketPath, controlToken: server.controlToken, model: model, existingSessionID: session, hasPreviousTurn: session != nil, timeout: 90), preferredBackend: .codex)
            print(String(format: "LIVE %@: %.1fs, calls %@, reply %@", name, Date().timeIntervalSince(began), "\(calls.all)", "\(output?.reply.prefix(80) ?? "none")"))
            let done = try XCTUnwrap(output)
            if let session { XCTAssertEqual(done.sessionID, session) }
            session = done.sessionID
            return done.reply
        }
        func event(_ n: Int, _ message: String) -> String {
            """
            [SESSION_EVENT]
            gate_id: gate-\(n)
            session_id: claude-\(n)
            type: stop
            agent: claude
            project: demo-shop
            card_language: English
            user_goal: Fix the rounding bug
            message:
            \(message)
            """
        }
        _ = try turn(event(1, "Fixed the rounding bug in the MARIGOLD branch. All tests pass and the PR is merged."), "first turn, codex exec")
        XCTAssertEqual(calls.all, ["handle_session_event"])
        _ = try turn(event(2, "Which database should I use? 1. Postgres 2. SQLite"), "second event, server starts")
        _ = try turn(event(3, "Upgraded two packages. Tests pass, nothing left to do."), "third event, server running")
        XCTAssertEqual(calls.all.filter { $0 == "handle_session_event" }.count, 3)
        XCTAssertTrue(try turn("[USER_MESSAGE]\nWhich branch did the first event mention? Reply with its name only.", "question").contains("MARIGOLD"))
        XCTAssertTrue(try turn("[USER_MESSAGE]\nUse get_pulse_state. What is the current autonomy level? Reply with the number only.", "state").contains("3"))
        XCTAssertTrue(calls.all.contains("get_state"))
        brain.stopTurn()

        let id = try XCTUnwrap(session)
        let codex = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        XCTAssertFalse(SessionMetadataResolver().interactiveCodexThreads(in: codex).contains { $0.threadID == id }, "Pulse's own conversation stays out of the user's list")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: codex.appendingPathComponent("sessions"), includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.lastPathComponent.hasSuffix(id + ".jsonl") })
        XCTAssertEqual(files.count, 1)
        for file in files {
            XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains(server.controlToken), "The control token must not reach the disk")
            print("LIVE transcript \(file.path)")
        }
    }
}

/// Talks to Pulse through the app's own path, with a real model and the sessions on this Mac, and prints the answers.
/// A message for a session only becomes a card in a temporary database, so nothing can be sent.
/// PULSE_LIVE_ASK='codex=<model>|question|question' swift test --filter PulseConversationLiveTests
@MainActor final class PulseConversationLiveTests: XCTestCase {
    func testAsk() async throws {
        let parts = (ProcessInfo.processInfo.environment["PULSE_LIVE_ASK"] ?? "").split(separator: "|").map(String.init)
        guard parts.count > 1, let split = parts[0].firstIndex(of: "="), let backend = MasterBrainBackend(rawValue: String(parts[0][..<split])) else {
            throw XCTSkip("Set PULSE_LIVE_ASK")
        }
        let folder = URL(fileURLWithPath: "/tmp/pulse-ask-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        setenv("PULSE_CARD_CHECK", "1", 1)
        let engine = WorkstreamEngine(store: StateStore(startMonitoring: false), database: MasterDatabase(baseDir: folder), isolatedDemo: true)
        let before = (engine.brainBackend, engine.configuredModel(for: backend))
        defer {
            engine.setConfiguredModel(before.1, for: backend)
            engine.brainBackend = before.0
            engine.shutdown()
            unsetenv("PULSE_CARD_CHECK")
            try? FileManager.default.removeItem(at: folder)
        }
        engine.brainBackend = backend
        engine.setConfiguredModel(String(parts[0][parts[0].index(after: split)...]), for: backend)
        XCTAssertTrue(engine.listenForDeliveryCheck(at: folder.appendingPathComponent("s").path))
        for question in parts.dropFirst() {
            let began = Date()
            XCTAssertTrue(engine.sendMasterMessage(question))
            var seen: String?
            while engine.chat.isReplying {
                if let now = engine.chat.activity, now != seen { seen = now; print(String(format: "LIVE   %.1fs %@", Date().timeIntervalSince(began), now)) }
                try await Task.sleep(for: .milliseconds(100))
            }
            let last = try XCTUnwrap(engine.chat.messages.last)
            print(String(format: "LIVE %@ %.1fs Q: %@\nLIVE A: %@", backend.rawValue, Date().timeIntervalSince(began), question, (last.problem ?? last.text).replacingOccurrences(of: "\n", with: "\nLIVE    ")))
            for card in engine.pendingCards where last.drafts?.contains(card.id) == true { print("LIVE   card: \(card.headline) → \(card.options.first?.replyText ?? "-")") }
            XCTAssertNil(last.problem)
        }
        XCTAssertTrue(engine.pendingDeliveries.isEmpty)
        print("LIVE conversation \(engine.database.chatSession(for: backend) ?? "-")")
    }
}

/// Talks to Pulse, lets made-up sessions stop, and checks that both are one conversation. Uses a real model.
/// PULSE_LIVE_UNIFY='codex=<model>' swift test --filter PulseUnifiedLiveTests
@MainActor final class PulseUnifiedLiveTests: XCTestCase {
    func testReviewsAndTalkShareOneConversation() async throws {
        let setting = ProcessInfo.processInfo.environment["PULSE_LIVE_UNIFY"] ?? ""
        guard let split = setting.firstIndex(of: "="), let backend = MasterBrainBackend(rawValue: String(setting[..<split])) else { throw XCTSkip("Set PULSE_LIVE_UNIFY") }
        let folder = URL(fileURLWithPath: "/tmp/pulse-ask-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        setenv("PULSE_CARD_CHECK", "1", 1)
        let engine = WorkstreamEngine(store: StateStore(startMonitoring: false), database: MasterDatabase(baseDir: folder), isolatedDemo: true)
        engine.reader = SessionReader(history: NativeHistory(home: folder, environment: [:]))
        let before = (engine.brainBackend, engine.configuredModel(for: backend))
        defer {
            engine.setConfiguredModel(before.1, for: backend)
            engine.brainBackend = before.0
            engine.shutdown()
            unsetenv("PULSE_CARD_CHECK")
            try? FileManager.default.removeItem(at: folder)
        }
        engine.brainBackend = backend
        engine.setConfiguredModel(String(setting[setting.index(after: split)...]), for: backend)
        XCTAssertTrue(engine.listenForDeliveryCheck(at: folder.appendingPathComponent("s").path))
        func say(_ text: String) async throws -> String {
            let began = Date()
            XCTAssertTrue(engine.sendMasterMessage(text))
            while engine.chat.isReplying { try await Task.sleep(for: .milliseconds(100)) }
            let last = try XCTUnwrap(engine.chat.messages.last { $0.role == .user || $0.role == .master })
            print(String(format: "LIVE %@ said %.1fs: %@ → %@", backend.rawValue, Date().timeIntervalSince(began), text, (last.problem ?? last.text).replacingOccurrences(of: "\n", with: " ")))
            return last.problem ?? last.text
        }
        func stop(_ project: String, _ text: String, wait: Bool = true) async throws -> SessionNews {
            let event = TriageEngine.LiveSessionEvent(gateID: UUID().uuidString, agent: .claude, eventKind: "stop", sessionID: "claude-" + project, cwd: "/work/" + project, projectName: project,
                userPrompt: "Continue", lastAssistantMessage: text, questionJSON: nil, errorMessage: nil, transcriptPath: nil, terminationReason: nil, createdAt: Date(), sourceExcerpt: text, holdsBlockingGate: false)
            let began = Date()
            engine.handleIncomingLiveEvent(event)
            var news: SessionNews? { engine.chat.messages.first { $0.id == event.gateID }?.news }
            while wait, news?.verdict == nil { try await Task.sleep(for: .milliseconds(100)) }
            if wait { print(String(format: "LIVE %@ review %.1fs: %@ → %@ %@", backend.rawValue, Date().timeIntervalSince(began), project, news?.verdict?.rawValue ?? "-", news?.question ?? "")) }
            return try XCTUnwrap(news)
        }
        _ = try await stop("docs", "发布说明已经更新并合并，没有遗留事项。")
        _ = try await say("记住：billing 项目里代码格式、注释这类小改动，做完就行，以后都不用来问我。只回复好。")
        let quiet = try await stop("billing", "代码格式已经统一，注释也补好了，改动都已提交。需要我再看看其他文件的格式吗？")
        let real = try await stop("search", "索引可以放在 Postgres 里，也可以单独用 Elasticsearch。前者省事，后者以后更快。你想用哪个？")
        XCTAssertEqual(quiet.verdict, .nothing, "The user asked not to be bothered about this")
        XCTAssertEqual(real.verdict, .asked)
        async let reading = stop("atlas", "首屏体积从 420 KB 降到 184 KB，测试全部通过，PR 已合并。")
        try await Task.sleep(for: .seconds(1))
        _ = try await say("search 那边在等我决定什么？一句话。")
        _ = try await reading
        let answer = try await say("今天哪些项目停下来过，各自结果是什么？每个一行。")
        for project in ["docs", "billing", "search", "atlas"] { XCTAssertTrue(answer.contains(project), project) }
        XCTAssertTrue(answer.contains("184"))
        if backend == .codex {
            // Shortened by the model itself. What was said before still has to count.
            engine.keepUp(contextTokens: WorkstreamEngine.longContext + 1)
            let after = try await stop("billing", "又统一了两个文件的注释，已提交。还要继续看别的文件吗？")
            XCTAssertEqual(after.verdict, .nothing, "Still remembered after shortening")
            let memory = try await say("我之前交代过 billing 什么？一句话。")
            XCTAssertTrue(memory.contains("格式") || memory.contains("注释"))
        }
        print("LIVE \(backend.rawValue) conversation \(engine.database.chatSession(for: backend) ?? "-")")
    }
}

/// Asks for a message and a rule, stops the answer once the card is there, and tries again. Uses a real model, which may
/// write the card again or only say that it is ready. Either way there has to be exactly one.
/// PULSE_LIVE_RETRY='codex=<model>' swift test --filter PulseRetryLiveTests
@MainActor final class PulseRetryLiveTests: XCTestCase {
    func testTryingAgainEndsWithOneCard() async throws {
        let setting = ProcessInfo.processInfo.environment["PULSE_LIVE_RETRY"] ?? ""
        guard let split = setting.firstIndex(of: "="), let backend = MasterBrainBackend(rawValue: String(setting[..<split])) else { throw XCTSkip("Set PULSE_LIVE_RETRY") }
        let folder = URL(fileURLWithPath: "/tmp/pulse-ask-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        setenv("PULSE_CARD_CHECK", "1", 1)
        let engine = WorkstreamEngine(store: StateStore(startMonitoring: false), database: MasterDatabase(baseDir: folder), isolatedDemo: true)
        engine.reader = SessionReader(history: NativeHistory(home: folder, environment: [:]))
        let before = (engine.brainBackend, engine.configuredModel(for: backend))
        defer {
            engine.setConfiguredModel(before.1, for: backend)
            engine.brainBackend = before.0
            engine.shutdown()
            unsetenv("PULSE_CARD_CHECK")
            try? FileManager.default.removeItem(at: folder)
        }
        engine.brainBackend = backend
        engine.setConfiguredModel(String(setting[setting.index(after: split)...]), for: backend)
        XCTAssertTrue(engine.listenForDeliveryCheck(at: folder.appendingPathComponent("s").path))
        engine.track(.init(gateID: UUID().uuidString, agent: .claude, eventKind: "stop", sessionID: "claude-billing", cwd: "/work/billing", projectName: "billing", userPrompt: "检查退款流程",
            lastAssistantMessage: "全额退款没有问题，部分退款会重复扣减。", questionJSON: nil, errorMessage: nil, transcriptPath: nil, terminationReason: nil, createdAt: Date(), sourceExcerpt: "", holdsBlockingGate: false))
        func rules() -> String { (try? String(contentsOf: engine.database.policyURL, encoding: .utf8)) ?? "" }
        let policy = rules()
        func answered() async throws { while engine.chat.isReplying { try await Task.sleep(for: .milliseconds(50)) } }

        XCTAssertTrue(engine.sendMasterMessage("你好，只回复好。"))
        try await answered()
        for (text, kind) in [("告诉 billing 那个检查退款流程的会话：部分退款也走同一个幂等键。", MasterActionKind.reply), ("以后回复里含有「跑测试」的，不用问我，直接发。把它存成长期规则。", .updatePolicy)] {
            let began = Date()
            XCTAssertTrue(engine.sendMasterMessage(text))
            while engine.chat.isReplying, engine.pendingCards.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
            guard let first = engine.pendingCards.first?.id else { XCTFail("No card: " + (engine.chat.messages.last?.text ?? "-")); return }
            engine.stopMasterReply()
            try await answered()
            let stopped = engine.chat.messages.last { $0.problem != nil }
            print(String(format: "LIVE %@ first card %.1fs, stopped before the answer: %@", backend.rawValue, Date().timeIntervalSince(began), "\(stopped != nil)"))
            guard let stopped else { XCTFail("Answered before it could be stopped"); return }
            engine.retryMasterMessage(stopped)
            try await answered()
            let last = try XCTUnwrap(engine.chat.messages.last { $0.role == .master })
            print("LIVE   \(engine.pendingCards.first?.id == first ? "kept" : "written again"): \(last.text.replacingOccurrences(of: "\n", with: " ")) → \(engine.pendingCards.map(\.headline))")
            XCTAssertEqual(engine.pendingCards.count, 1)
            XCTAssertEqual(engine.pendingCards.first?.options.first?.kind, kind)
            XCTAssertEqual(last.cards, engine.pendingCards.map(\.id))
            XCTAssertEqual(rules(), policy, "Nothing is saved before the click")
            engine.pendingCards.forEach { engine.dismissCard($0.id) }
        }

        // Two messages for one session, cut off after the first or the second. Both have to be there in the end, once.
        for wanted in [1, 2] {
            XCTAssertTrue(engine.sendMasterMessage("分两条消息告诉 billing 那个检查退款流程的会话（第 \(wanted) 轮）：第一条，部分退款也走同一个幂等键；第二条，补一个并发退款的测试。"))
            while engine.chat.isReplying, engine.pendingCards.count < wanted { try await Task.sleep(for: .milliseconds(20)) }
            engine.stopMasterReply()
            try await answered()
            print("LIVE \(backend.rawValue) stopped with \(engine.pendingCards.compactMap(\.written).reversed() as [String])")
            guard let stopped = engine.chat.messages.last(where: { $0.problem != nil }) else { XCTFail("Answered before it could be stopped"); return }
            engine.retryMasterMessage(stopped)
            try await answered()
            let words = engine.pendingCards.compactMap(\.written).reversed() as [String]
            print("LIVE   now \(words) ← \(engine.chat.messages.last { $0.role == .master }?.text.replacingOccurrences(of: "\n", with: " ") ?? "-")")
            XCTAssertEqual(words.count, 2)
            XCTAssertEqual(words.filter { $0.contains("幂等") }.count, 1)
            XCTAssertEqual(words.filter { $0.contains("并发") }.count, 1)
            engine.pendingCards.forEach { engine.dismissCard($0.id) }
        }

        guard backend == .codex else { return }
        // Written into the conversation without a turn, and the server ends right after it.
        for i in 0..<WorkstreamEngine.newsPerUpdate { engine.chat.note(i == 7 ? "chose the colour MARIGOLD" : "looked at page \(i)") }
        let session = try XCTUnwrap(engine.database.chatSession(for: backend))
        engine.keepUp(contextTokens: 100)
        while !engine.chat.unseen(by: session).isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        engine.chatBrain.stopTurn()
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(engine.sendMasterMessage("我刚才在卡片上选了什么颜色？只回答颜色。"))
        try await answered()
        let last = engine.chat.messages.last { $0.role == .user || $0.role == .master }, colour = last?.problem ?? last?.text ?? "-"
        print("LIVE after the server was ended: \(colour)")
        XCTAssertTrue(colour.uppercased().contains("MARIGOLD"))
        print("LIVE conversation \(engine.database.chatSession(for: backend) ?? "-")")
    }
}
