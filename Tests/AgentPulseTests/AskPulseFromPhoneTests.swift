import XCTest
@testable import AgentPulse

/// Asks through the same code as the phone, with a temporary database and a stand-in for the model.
@MainActor final class AskPulseFromPhoneTests: XCTestCase {
    private var folder: URL!
    private var engine: WorkstreamEngine!
    private var path = ""
    private var model = ""

    override func setUp() async throws {
        folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ask-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        setenv("PULSE_CARD_CHECK", "1", 1)
        engine = WorkstreamEngine(store: StateStore(startMonitoring: false), database: MasterDatabase(baseDir: folder), isolatedDemo: true)
        engine.runTurn = { _, _ in XCTFail("No test may reach a model"); return .failure(.timedOut) }
        model = engine.activeConfiguredModel
    }

    override func tearDown() async throws {
        engine.setConfiguredModel(model, for: engine.brainBackend)
        engine.shutdown()
        engine = nil
        unsetenv("PULSE_CARD_CHECK")
        setenv("PATH", path, 1)
        try? FileManager.default.removeItem(at: folder)
    }

    private func card(_ id: String = "card", at date: Date = Date(), state: MasterCardState = .pending, kind: String = "stop") -> MasterDecisionCard {
        MasterDecisionCard(id: id, createdAt: date, updatedAt: date, sessionID: "claude-" + id, agent: .claude, projectName: "demo", eventKind: kind,
                           headline: "要提交吗？", state: state, options: [MasterActionOption(id: "1", label: "提交", kind: .reply, replyText: "提交")])
    }
    private func ask(_ id: String, _ text: String) -> String {
        MobileBridge.ask(.init(Action: "askPulse", ID: id, Text: text, Option: ""), engine: engine).Error
    }
    private func shown(_ id: String = "card") throws -> MobileBridge.Entry {
        MobileBridge.entry(for: try XCTUnwrap(engine.feedItems.first { $0.id == id }), session: "session:s", engine: engine)
    }
    private func send(_ command: String) throws -> MasterControlResponse {
        let json = #"{"kind":"control","token":"","command":"\#(command)","sessionId":"claude-card","memoryNote":"asked, not told"}"#
        return engine.handleControlRequest(try JSONDecoder().decode(MasterControlRequest.self, from: Data(json.utf8)), fromChat: true)
    }
    private func wait(for what: String, until ready: () -> Bool) async throws {
        for _ in 0..<300 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out: \(what)")
    }

    /// Lets a question reach `runTurn`. The command-line tool only has to exist, because nothing starts it.
    private func connect(_ turn: @escaping @Sendable (LocalCLIBrain.HarnessTurnInput) -> String?) throws {
        let backend = engine.brainBackend
        let tool = folder.appendingPathComponent(backend.rawValue)
        try "#!/bin/sh\nexit 1\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        setenv("PATH", folder.path + ":" + path, 1)
        engine.setConfiguredModel("stand-in", for: backend)
        XCTAssertTrue(engine.listenForDeliveryCheck(at: folder.appendingPathComponent("s").path))
        engine.runTurn = { input, _ in turn(input).map { .success(.init(reply: $0, sessionID: nil, usedBackend: backend)) } ?? .failure(.timedOut) }
    }

    func testAskingAnswersOnTheCardAndDecidesNothing() async throws {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        try connect { input in
            XCTAssertTrue(input.promptBody.contains("has not decided"))
            XCTAssertTrue(input.promptBody.hasSuffix("直接帮我提交吧"))
            release.wait()
            return "只会提交两个文件。"
        }
        engine.prepareDeliveryCheck(card())
        let before = try shown()
        XCTAssertNil(before.Answers)

        XCTAssertEqual(ask(before.ID, " 直接帮我提交吧\n"), "", "Returns before Pulse has answered")
        XCTAssertEqual(try shown().Answers, [.init(Question: "直接帮我提交吧", Answer: nil)])

        XCTAssertEqual(ask(before.ID, "还有呢？"), T("Pulse 正在回答其他问题，请稍后再问", "Pulse is answering another question. Try again in a moment."))
        XCTAssertEqual(try shown().Answers?.count, 1, "A refused question leaves nothing behind")

        try await wait(for: "the turn") { engine.currentTurnIsQuestion }
        for command in ["reply_session", "spawn_task", "focus_session", "update_policy", "update_workstream", "save_memory", "handle_session_event", "anything_new"] {
            XCTAssertEqual(try send(command).status, "denied", command)
        }
        XCTAssertTrue(try send("get_state").ok)
        let memory = (try? String(contentsOf: folder.appendingPathComponent("MEMORY.md"), encoding: .utf8)) ?? ""
        XCTAssertFalse(memory.contains("asked, not told"))

        release.signal()
        try await wait(for: "the answer") { !engine.isMasterReplying }
        let after = try shown()
        XCTAssertEqual(after.Answers, [.init(Question: "直接帮我提交吧", Answer: "只会提交两个文件。")])
        XCTAssertEqual(after.ID, before.ID, "A new ID would drop the phone's draft")
        XCTAssertEqual(after.State, "待拍板")
        XCTAssertEqual(after.Choices, before.Choices)
        XCTAssertTrue(engine.pendingDeliveries.isEmpty)
        XCTAssertFalse(engine.currentTurnIsQuestion)
    }

    func testAskingDoesNotCloseAnOldDecisionWhoseSessionIsGone() throws {
        engine.prepareDeliveryCheck(card())
        // Only a card that is new to the list is checked for its age, so this one is still open.
        engine.prepareDeliveryCheck(card(at: Date().addingTimeInterval(-3 * 3600)))
        let before = try shown()
        XCTAssertEqual(before.State, "待拍板")
        XCTAssertEqual(ask(before.ID, "会改到什么？"), "")
        let after = try shown()
        XCTAssertEqual(after.State, "待拍板")
        XCTAssertEqual(after.ID, before.ID)
        XCTAssertNotNil(after.Answers?.first?.Answer, "Without a model the card says there was no answer")
    }

    func testAskingDoesNotPushAnOldDecisionOutOfTheList() throws {
        engine.prepareDeliveryCheck(card())
        for i in 0..<159 { engine.prepareDeliveryCheck(card("note-\(i)", state: .resolved, kind: "master_note")) }
        XCTAssertEqual(engine.feedItems.count, 160)
        let id = try shown().ID
        XCTAssertEqual(ask(id, "会改到什么？"), "")
        XCTAssertEqual(try shown().ID, id)
        XCTAssertEqual(try shown().Answers?.count, 1)
        XCTAssertEqual(engine.feedItems.count, 160)
    }

    func testOnlyTheOpenVersionOfACardCanBeAskedAbout() throws {
        engine.prepareDeliveryCheck(card("done", state: .resolved))
        engine.prepareDeliveryCheck(card(at: Date().addingTimeInterval(-60)))
        let old = try shown().ID
        engine.prepareDeliveryCheck(card())
        let current = try shown().ID
        XCTAssertNotEqual(old, current)

        let changed = T("事项已变化，请刷新", "The question changed. Refresh.")
        for id in [old, "card:card", "card:gone:0", try shown("done").ID] { XCTAssertEqual(ask(id, "为什么？"), changed, id) }
        let noCard = T("只能就待拍板的卡片追问 Pulse", "You can only ask Pulse about an open decision")
        for id in ["", "gate:card", "session:claude-card:0", "native:claude-card:0", "history:native:claude-card:1", "/tmp"] {
            XCTAssertEqual(ask(id, "为什么？"), noCard, id)
        }
        for text in ["", " \n\t"] { XCTAssertEqual(ask(current, text), T("请先写下问题", "Write a question first")) }
        XCTAssertEqual(ask(current, String(repeating: "a", count: 16_001)), T("问题过长", "The question is too long"))
        XCTAssertTrue(engine.cardAnswers.isEmpty)
        XCTAssertFalse(engine.feedItems.contains { $0.eventKind == "user" })

        XCTAssertEqual(ask(current, String(repeating: "a", count: 16_000)), "")
    }

    func testTheFeedCarriesOnlyTheLatestAnswersAndCutsLongOnes() throws {
        XCTAssertNil(MobileBridge.answers([]))
        var asked = (1...7).map { CardAnswer(question: "q\($0)", answer: "a\($0)") }
        XCTAssertEqual(MobileBridge.answers(asked)?.map(\.Question), ["q3", "q4", "q5", "q6", "q7"])
        asked = [CardAnswer(question: String(repeating: "问", count: 1_001), answer: String(repeating: "答", count: 4_001)),
                 CardAnswer(question: String(repeating: "问", count: 1_000))]
        let cut = try XCTUnwrap(MobileBridge.answers(asked))
        XCTAssertEqual(cut[0].Question, String(repeating: "问", count: 999) + "…")
        XCTAssertEqual(cut[0].Answer, String(repeating: "答", count: 3_999) + "…")
        XCTAssertEqual(cut[1].Question, String(repeating: "问", count: 1_000))

        func json(_ entry: MobileBridge.Entry) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any])
        }
        engine.prepareDeliveryCheck(card())
        var entry = try shown()
        XCTAssertNil(try json(entry)["Answers"], "An older phone sees the same card as before")
        entry.Answers = MobileBridge.answers([CardAnswer(question: "q", answer: "a"), CardAnswer(question: "waiting")])
        XCTAssertEqual(try json(entry)["Answers"] as? [[String: String]], [["Question": "q", "Answer": "a"], ["Question": "waiting"]])
    }
}
