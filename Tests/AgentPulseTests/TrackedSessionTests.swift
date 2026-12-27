import XCTest
@testable import AgentPulse

/// Pulse looks up sessions in a temporary home folder. No model and none of the user's own sessions are used.
@MainActor final class TrackedSessionTests: XCTestCase {
    private var home: URL!
    private var engine: WorkstreamEngine!
    private var store: StateStore!
    private var restore: () -> Void = {}
    private let shop = "11111111-0000-4000-8000-000000000001", blog = "11111111-0000-4000-8000-000000000002"

    override func setUp() async throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("track-" + UUID().uuidString.prefix(8)).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        setenv("PULSE_CARD_CHECK", "1", 1)
        store = StateStore(startMonitoring: false)
        engine = WorkstreamEngine(store: store, database: MasterDatabase(baseDir: home.appendingPathComponent("pulse")), isolatedDemo: true)
        engine.reader = SessionReader(history: NativeHistory(home: home, environment: [:]))
        engine.runTurn = { _, _ in XCTFail("No test may reach a model"); return .failure(.timedOut) }
    }

    override func tearDown() async throws {
        restore()
        engine.shutdown()
        engine = nil
        unsetenv("PULSE_CARD_CHECK")
        try? FileManager.default.removeItem(at: home)
    }

    // MARK: Helpers

    private func event(_ id: String, _ text: String?, _ agent: AgentKind = .claude, kind: String = "stop", error: String? = nil, cwd: String = "/work/shop",
                       prompt: String? = nil, path: String? = nil, at date: Date = Date()) -> TriageEngine.LiveSessionEvent {
        .init(gateID: UUID().uuidString, agent: agent, eventKind: kind, sessionID: id, cwd: cwd, projectName: "fallback", userPrompt: prompt, lastAssistantMessage: text,
              questionJSON: nil, errorMessage: error, transcriptPath: path, terminationReason: nil, createdAt: date, sourceExcerpt: "", holdsBlockingGate: false)
    }
    private func card(_ session: String, _ question: String) -> MasterDecisionCard {
        MasterDecisionCard(id: "card-" + session, createdAt: Date(), updatedAt: Date(), sessionID: session, agent: .claude, projectName: "shop", eventKind: "stop",
                           headline: question, state: .pending, options: [MasterActionOption(id: "1", label: "Postgres", kind: .reply, replyText: "Postgres")])
    }
    private func live(_ id: String, _ agent: AgentKind, _ status: AgentStatus, tool: String? = nil) -> AgentSession {
        AgentSession(id: id, agent: agent, status: status, source: .hook, cwd: "/work/shop", projectName: "shop", currentTool: tool, startedAt: Date(), updatedAt: Date())
    }
    /// Claude keeps one file per session. Each message is (role, text, folder).
    @discardableResult private func claude(_ id: String, _ messages: [(String, String, String)], minutesAgo: Double = 0) throws -> URL {
        let folder = home.appendingPathComponent(".claude/projects/work")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(id + ".jsonl")
        let rows = try messages.enumerated().map { n, m -> String in
            var row: [String: Any] = ["sessionId": id, "uuid": "\(n)", "type": m.0, "cwd": m.2, "timestamp": "2026-12-20T10:00:0\(n % 10).000Z", "message": ["content": m.1, "stop_reason": "end_turn"]]
            if n > 0 { row["parentUuid"] = "\(n - 1)" }
            return String(decoding: try JSONSerialization.data(withJSONObject: row), as: UTF8.self)
        }
        try (rows.joined(separator: "\n") + "\n").write(to: url, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60 * minutesAgo)], ofItemAtPath: url.path)
        return url
    }
    private func request(_ command: String, _ fields: [String: Any] = [:]) throws -> MasterControlRequest {
        try JSONDecoder().decode(MasterControlRequest.self, from: JSONSerialization.data(withJSONObject: fields.merging(["kind": "control", "token": "", "command": command]) { $1 }))
    }
    private func look(_ command: String, _ fields: [String: Any] = [:]) async throws -> [String: Any] {
        let found = await engine.lookUp(try request(command, fields)), response = try XCTUnwrap(found)
        XCTAssertTrue(response.ok, response.message)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(response.payloadJSON).utf8)) as? [String: Any])
    }
    private func find(_ fields: [String: Any] = [:]) async throws -> [[String: Any]] {
        let found = try await look("find_sessions", fields)
        return try XCTUnwrap(found["sessions"] as? [[String: Any]])
    }
    private func ids(_ rows: [[String: Any]]) -> [String] { rows.compactMap { $0["id"] as? String } }

    // MARK: Keeping track

    func testAStopIsWrittenDownAndSurvivesARestart() async throws {
        engine.track(event("claude-a", "## **Fixed** the rounding\nbug in `cart.swift`.", prompt: "Fix the rounding bug"))
        engine.track(event("claude-a", nil, kind: "question"))
        engine.track(event("agy-b", nil, .agy, kind: "error", error: "Build failed"))
        _ = engine.database.loadTrackedSessions()
        let again = Dictionary(uniqueKeysWithValues: engine.database.loadTrackedSessions().map { ($0.id, $0) })
        XCTAssertEqual(again, engine.tracked)
        XCTAssertEqual(again["claude-a"]?.outcome, "Fixed the rounding bug in cart.swift.", "A question does not erase the last result")
        XCTAssertEqual(again["claude-a"]?.goal, "Fix the rounding bug")
        XCTAssertEqual(again["claude-a"]?.project, "shop")
        XCTAssertEqual(again["agy-b"]?.outcome, "Build failed")
        XCTAssertEqual(again["agy-b"]?.failed, true)
    }

    func testTheListJoinsRecordsLiveSessionsAndOpenQuestions() async throws {
        try claude(shop, [("user", "Pick a database", "/work/shop"), ("assistant", "Postgres or SQLite?", "/work/shop")], minutesAgo: 50)
        try claude(blog, [("user", "Write the post", "/work/blog"), ("assistant", "Done.", "/work/blog")], minutesAgo: 90)
        engine.track(event("agy-c", "Deployed.", .agy, cwd: "/work/api", at: Date().addingTimeInterval(-7200)))
        engine.prepareDeliveryCheck(card("claude-" + shop, "Which database?"))
        store.showSample([live("claude-" + shop, .claude, .done), live("codex-d", .codex, .tool, tool: "Bash")])

        let rows = try await find()
        XCTAssertEqual(ids(rows), ["codex-d", "claude-" + shop, "claude-" + blog, "agy-c"], "Newest first")
        XCTAssertEqual(rows.map { $0["status"] as? String }, ["running", "waiting", "idle", "idle"])
        XCTAssertEqual(rows.map { $0["project"] as? String }, ["shop", "shop", "blog", "api"])
        XCTAssertEqual(rows[0]["now"] as? String, "Bash")
        XCTAssertEqual(rows[1]["question"] as? String, "Which database?")
        XCTAssertEqual(rows[1]["title"] as? String, "Pick a database")
        XCTAssertEqual(rows[3]["last"] as? String, "Deployed.")
        XCTAssertFalse("\(rows)".contains(home.path), "Pulse cannot open files, so it is not given paths")

        let waiting = try await find(["status": "waiting"]), byProject = try await find(["project": "BLOG"])
        XCTAssertEqual(ids(waiting), ["claude-" + shop])
        XCTAssertEqual(ids(byProject), ["claude-" + blog])
        engine.dismissCard("card-claude-" + shop)
        let after = try await find(["status": "waiting"])
        XCTAssertEqual(ids(after), [], "An answered question is no longer open")
    }

    func testAWorktreeAnywhereIsNamedAfterItsRepository() async throws {
        let tree = home.appendingPathComponent("trees/shop/t3-0de0")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        try "gitdir: /work/shop-api/.git/worktrees/t3-0de0\n".write(to: tree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        try claude(shop, [("user", "hi", tree.path)])
        let rows = try await find()
        XCTAssertEqual(rows.first?["project"] as? String, "shop-api")
        XCTAssertNil(ProjectNaming.repository(at: home.path))
    }

    // MARK: Reading

    func testSearchFindsWhatWasSaidAndReadingStartsThere() async throws {
        var talk = (0..<30).map { ($0 % 2 == 0 ? "user" : "assistant", "message \($0)", "/work/shop") }
        talk[7].1 = "The invite endpoint returned HTTP 429, so I lowered the batch size to 40."
        try claude(shop, talk)
        try claude(blog, [("user", "hello", "/work/blog"), ("assistant", "batch", "/work/blog")])

        let rows = try await find(["query": "BATCH 429"])
        XCTAssertEqual(ids(rows), ["claude-" + shop], "Every word has to be in the same message")
        let match = try XCTUnwrap((rows[0]["matches"] as? [[String: Any]])?.first)
        XCTAssertEqual(match["n"] as? Int, 7)

        let near = try await look("read_session", ["sessionId": "claude-" + shop, "around": 7])
        XCTAssertEqual((near["messages"] as? [[String: Any]])?.compactMap { $0["n"] as? Int }, Array(5..<11))
        let latest = try await look("read_session", ["sessionId": "claude-" + shop])
        XCTAssertEqual((latest["messages"] as? [[String: Any]])?.count, 30)
        XCTAssertEqual((latest["session"] as? [String: Any])?["title"] as? String, "message 0")
        XCTAssertNil(latest["before"])

        let note = try await look("find_sessions", ["query": "429"])["note"] as? String
        XCTAssertEqual(note, MasterPrompts.Result.searched(2, of: 2))
        let titles = try await find(["query": "hello"]), nothing = try await find(["query": "nowhere"])
        XCTAssertEqual(ids(titles), ["claude-" + blog])
        XCTAssertTrue(nothing.isEmpty)
        let missing = await engine.lookUp(try request("read_session", ["sessionId": "claude-gone"]))
        XCTAssertEqual(missing?.message, MasterPrompts.Result.notFound)
    }

    func testLongSessionsAreReadInPages() async throws {
        try claude(shop, (0..<12).map { ($0 % 2 == 0 ? "user" : "assistant", "\($0) " + String(repeating: "x", count: $0 == 11 ? 9_000 : 3_000), "/work/shop") })
        var seen = [Int](), before: Int?
        repeat {
            var fields: [String: Any] = ["sessionId": "claude-" + shop]
            fields["before"] = before
            let page = try await look("read_session", fields), messages = try XCTUnwrap(page["messages"] as? [[String: Any]])
            XCTAssertLessThan(messages.reduce(0) { $0 + (($1["text"] as? String)?.count ?? 0) }, 17_000)
            seen = messages.compactMap { $0["n"] as? Int } + seen
            before = page["before"] as? Int
        } while before != nil && seen.count < 50
        XCTAssertEqual(seen, Array(0..<12))
        let cut = try await look("read_session", ["sessionId": "claude-" + shop]), whole = try await look("read_session", ["sessionId": "claude-" + shop, "around": 11])
        XCTAssertTrue(((cut["messages"] as? [[String: Any]])?.last?["text"] as? String)?.hasSuffix("(3003 more characters)") == true)
        XCTAssertEqual(((whole["messages"] as? [[String: Any]])?.last?["text"] as? String)?.count, 9_003)
    }

    func testASessionThatMovedFoldersOrIsStillWrittenCanBeRead() async throws {
        let url = try claude(shop, [("user", "start", "/work/shop"), ("assistant", "moving", "/work/other")])
        let row = SessionRow(id: "claude-" + shop, agent: "claude", project: "shop", title: "", updated: Date(), path: url.path, cwd: "/work/shop")
        let first = await engine.reader.messages(of: row)
        XCTAssertEqual(first.map(\.text), ["start", "moving"])
        let file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
        try file.write(contentsOf: Data(#"{"sessionId":"\#(shop)","uuid":"2","parentUuid":"1","type":"user","cwd":"/work/other","message":{"content":"next"}}"#.utf8) + Data([10]))
        try file.close()
        let second = await engine.reader.messages(of: row)
        XCTAssertEqual(second.map(\.text), ["start", "moving", "next"])
    }

    func testAntigravityAndCodexSessionsAreReadWithoutToolOutput() async throws {
        let agy = home.appendingPathComponent("logs"), codex = home.appendingPathComponent("rollout.jsonl")
        try FileManager.default.createDirectory(at: agy, withIntermediateDirectories: true)
        try "short\n".write(to: agy.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)
        try #"""
        {"type":"USER_INPUT","created_at":"2026-12-20T10:00:00Z","content":"<USER_REQUEST>\nShip it\n</USER_REQUEST>\n<ADDITIONAL_METADATA>local time</ADDITIONAL_METADATA>"}
        {"type":"GENERIC","created_at":"2026-12-20T10:00:01Z","content":"tool output"}
        {"type":"PLANNER_RESPONSE","created_at":"2026-12-20T10:00:02Z","thinking":"hidden"}
        {"type":"PLANNER_RESPONSE","created_at":"2026-12-20T10:00:03Z","content":"Shipped."}
        """#.write(to: agy.appendingPathComponent("transcript_full.jsonl"), atomically: true, encoding: .utf8)
        engine.track(event("agy-c", "Shipped.", .agy, path: agy.appendingPathComponent("transcript.jsonl").path))
        let page = try await look("read_session", ["sessionId": "agy-c"])
        XCTAssertEqual((page["messages"] as? [[String: Any]])?.compactMap { $0["text"] as? String }, ["Ship it", "Shipped."])

        try #"""
        {"type":"session_meta","payload":{"id":"\#(shop)","cwd":"/work/shop"}}
        {"type":"event_msg","payload":{"type":"task_started","turn_id":"t"}}
        {"type":"event_msg","payload":{"type":"item_completed","turn_id":"t","thread_id":"\#(shop)","item":{"id":"1","type":"UserMessage","content":[{"type":"text","text":"Run it"}]}}}
        {"type":"response_item","payload":{"type":"function_call_output","output":"tool output"}}
        {"type":"event_msg","payload":{"type":"item_completed","turn_id":"t","thread_id":"\#(shop)","item":{"id":"2","type":"AgentMessage","content":[{"type":"Text","text":"It ran."}]}}}
        """#.write(to: codex, atomically: true, encoding: .utf8)
        let row = SessionRow(id: "codex-" + shop, agent: "codex", project: "", title: "", updated: Date(), path: codex.path, cwd: "/elsewhere")
        let messages = await engine.reader.messages(of: row)
        XCTAssertEqual(messages.map(\.text), ["Run it", "It ran."])
    }

    // MARK: Talking to Pulse

    /// Runs one message to Pulse and calls `during` while Pulse is answering it.
    private func talk(_ text: String, during: () async throws -> Void = {}) async throws -> String {
        let backend = engine.brainBackend, model = engine.activeConfiguredModel, path = ProcessInfo.processInfo.environment["PATH"] ?? "", engine = engine!
        restore = { engine.setConfiguredModel(model, for: backend); setenv("PATH", path, 1) }
        let tool = home.appendingPathComponent(backend.rawValue)
        try "#!/bin/sh\nexit 1\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        setenv("PATH", home.path + ":" + path, 1)
        engine.setConfiguredModel("stand-in", for: backend)
        XCTAssertTrue(engine.listenForDeliveryCheck(at: home.appendingPathComponent("s").path))
        final class Box: @unchecked Sendable { var prompt = "" }
        let box = Box(), started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        engine.runTurn = { input, backend in
            box.prompt = input.promptBody
            started.signal()
            release.wait()
            return .success(.init(reply: "ok", sessionID: nil, usedBackend: backend))
        }
        let taken = engine.sendMasterMessage(text)
        XCTAssertTrue(taken)
        await withCheckedContinuation { done in DispatchQueue.global().async { started.wait(); done.resume() } }
        try await Task.sleep(for: .milliseconds(50))
        defer { release.signal() }
        try await during()
        release.signal()
        for _ in 0..<300 where engine.isMasterReplying { try await Task.sleep(for: .milliseconds(10)) }
        return box.prompt
    }

    func testAMessageCarriesWhatIsOpenAndRunning() async throws {
        engine.track(event("claude-new", "Merged the PR.", at: Date().addingTimeInterval(-600)))
        engine.track(event("claude-ask", "Postgres or SQLite?"))
        engine.prepareDeliveryCheck(card("claude-ask", "Which database?"))
        store.showSample([live("codex-d", .codex, .tool, tool: "Bash")])
        let prompt = try await talk("怎么样了？")
        XCTAssertTrue(prompt.hasSuffix("[USER_MESSAGE]\n怎么样了？"))
        for line in ["[claude-ask] shop · fallback: Which database?", "[codex-d] shop · shop: Bash"] { XCTAssertTrue(prompt.contains(line), line + "\n" + prompt) }
    }

    func testLookupsRunOutWithinOneMessage() async throws {
        engine.track(event("claude-a", "Done."))
        engine.lookupsLeft = 1
        _ = try await find()
        let refused = await engine.lookUp(try request("find_sessions"))
        XCTAssertEqual(refused?.message, MasterPrompts.Result.lookedEnough)
        _ = try await talk("再查一次") { let rows = try await self.find(); XCTAssertEqual(rows.count, 1) }
        let other = await engine.lookUp(try request("save_memory"))
        XCTAssertNil(other, "Only the two lookups are answered here")
    }

    func testTheStateStaysShort() {
        store.showSample((0..<200).map { live("claude-\($0)", .claude, .tool, tool: String(repeating: "很长的命令", count: 100)) })
        let state = engine.pulseState()
        XCTAssertTrue(state.contains("and 188 more"))
        XCTAssertLessThan(state.count, 4_000)
    }

    func testAMessageForASessionWaitsForTheUserAndKeepsItsQuestionOpen() async throws {
        engine.track(event("claude-ask", "Postgres or SQLite?"))
        let question = card("claude-ask", "Which database?")
        engine.prepareDeliveryCheck(question)
        var response: MasterControlResponse?
        _ = try await talk("告诉它用 Postgres") {
            let event = self.engine.handleControlRequest(try self.request("handle_session_event", ["sessionId": "claude-ask", "decision": "propose_or_auto", "headline": "Made up"]), fromChat: true)
            XCTAssertEqual(event.message, MasterPrompts.Result.noEvent)
            response = self.engine.handleControlRequest(try self.request("reply_session", ["sessionId": "claude-ask", "prompt": "Use Postgres 17."]), fromChat: true)
        }
        XCTAssertEqual(response?.status, "pending_approval")
        XCTAssertEqual(response?.message, MasterPrompts.Result.unconfirmed)
        let draft = try XCTUnwrap(engine.pendingCards.first { $0.id == response?.approvalId })
        XCTAssertEqual(draft.options.map(\.kind), [.reply, .dismiss])
        XCTAssertEqual(draft.options[0].displayAction, "Use Postgres 17.", "The user sees the exact words that will be sent")
        XCTAssertEqual(draft.options[0].targetSessionID, "claude-ask")
        XCTAssertTrue(engine.pendingDeliveries.isEmpty)
        XCTAssertTrue(engine.pendingCards.contains { $0.id == question.id })
        XCTAssertEqual(engine.sessionRows().first?.question, "Which database?")

        engine.dismissCard(draft.id)
        XCTAssertEqual(engine.pendingCards.map(\.id), [question.id], "Not sending it leaves the session's own question open")
        func write(_ fields: [String: Any]) throws -> MasterControlResponse { engine.handleControlRequest(try request("reply_session", fields), fromChat: true) }
        _ = try await talk("告诉它们") {
            XCTAssertEqual(try write(["prompt": "To whom?"]).message, MasterPrompts.Result.notFound)
            XCTAssertEqual(try write(["sessionId": "claude-x", "prompt": "Hi"]).message, MasterPrompts.Result.notFound)
            self.engine.catalog = [NativeSession(id: "x", provider: "claude", nativeID: "x", cwd: "/work/shop", title: "Fix the checkout", updatedAt: Date())]
            let named = try write(["sessionId": "claude-x", "prompt": "Hi"])
            XCTAssertTrue(self.engine.pendingCards.first { $0.id == named.approvalId }?.headline.contains("Fix the checkout") == true, "The card names the session it is for")
        }
    }

    func testAMessageWaitsWhileItsSessionGoesOn() async throws {
        let ask = Date().addingTimeInterval(-10_000), old = Date().addingTimeInterval(-9_000)
        engine.track(event("claude-ask", "Postgres or SQLite?"))
        var question = card("claude-ask", "Which database?")
        question.eventCreatedAt = Date().addingTimeInterval(-60)
        engine.prepareDeliveryCheck(question)
        var draft: String?
        _ = try await talk("告诉它用 Postgres") { draft = self.engine.handleControlRequest(try self.request("reply_session", ["sessionId": "claude-ask", "prompt": "Use Postgres 17."]), fromChat: true).approvalId }
        // One for a session that is no longer open, written hours ago.
        engine.prepareDeliveryCheck(MasterDecisionCard(id: "old", createdAt: old, updatedAt: old, eventCreatedAt: ask, isPulseDraft: true, sessionID: "claude-gone", agent: .claude,
                                                       projectName: "shop", eventKind: "stop", headline: "Send this?", state: .pending))
        try await Task.sleep(for: .milliseconds(20))
        engine.handleImmediateSessionUpdates(sessions: [live("claude-ask", .claude, .tool, tool: "Bash")])
        XCTAssertEqual(Set(engine.pendingCards.map(\.id)), ["old", try XCTUnwrap(draft)], "The session's own question is over. What Pulse wrote is still the user's to send.")
    }

    func testAWaitingCardOutlivesHundredsOfNewerOnes() throws {
        func save(_ id: String, _ seconds: Double, _ state: MasterCardState) {
            let date = Date().addingTimeInterval(seconds)
            engine.database.saveFeedItem(MasterDecisionCard(id: id, createdAt: date, updatedAt: date, isPulseDraft: state == .pending ? true : nil, projectName: "shop", eventKind: "stop", headline: id, state: state))
        }
        save("waiting", 0, .pending)
        save("done", 1, .resolved)
        for n in 0..<250 { save("n\(n)", Double(n + 2), .resolved) }
        let loaded = engine.database.loadFeedItems(limit: 120).map(\.id)
        XCTAssertEqual(loaded.first, "waiting")
        XCTAssertEqual(loaded.count, 121)
        XCTAssertEqual(engine.database.loadFeedItems(limit: 1_000).count, 201, "Finished ones are still cleared away")
        save("waiting", 0, .resolved)
        XCTAssertEqual(engine.database.loadFeedItems(limit: 1_000).count, 200)

        let sqlite = Process()
        sqlite.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        sqlite.arguments = [home.appendingPathComponent("pulse/master.db").path, "INSERT INTO master_feed (id, payload_json, created_at) VALUES ('broken', '{\"state', 0);"]
        try sqlite.run()
        sqlite.waitUntilExit()
        XCTAssertEqual(sqlite.terminationStatus, 0)
        XCTAssertEqual(engine.database.loadFeedItems(limit: 1_000).count, 200, "One that cannot be read does not hide the others")
        save("late", 500, .resolved)
        XCTAssertEqual(engine.database.loadFeedItems(limit: 1_000).last?.id, "late")
    }

    func testARuleIsSavedOnlyAfterTheUserConfirms() async throws {
        func rules() -> String { (try? String(contentsOf: engine.database.policyURL, encoding: .utf8)) ?? "" }
        let before = rules(), level = engine.autonomyLevel
        defer { engine.autonomyLevel = level }
        var answers = [MasterControlResponse]()
        // Even the highest level lets Pulse act on sessions, not change its own limits because of something it read.
        for (level, directive) in zip([MasterAutonomyLevel.allCases.first, .allCases.last], ["ALLOW", "DENY"]) {
            engine.autonomyLevel = try XCTUnwrap(level)
            _ = try await talk("以后这类不用问我") {
                answers.append(self.engine.handleControlRequest(try self.request("update_policy", ["directive": directive, "pattern": "run tests\n- [ALLOW] deploy"]), fromChat: true))
            }
        }
        XCTAssertEqual(answers.map(\.message), [MasterPrompts.Result.unconfirmed, MasterPrompts.Result.unconfirmed])
        XCTAssertEqual(rules(), before, "Nothing is written before the click")
        let cards = try answers.map { answer in try XCTUnwrap(engine.pendingCards.first { $0.id == answer.approvalId }) }
        XCTAssertEqual(Set(cards.compactMap(\.mergeKey)).count, 2, "Each stands alone. The phone leaves out cards without a key.")
        for card in cards {
            XCTAssertTrue(card.headline.contains("run tests - [ALLOW] deploy"), "The whole rule is on the card, on one line: " + card.headline)
        }
        engine.executeOption(try XCTUnwrap(cards[1].options.last), onCardID: cards[1].id)
        XCTAssertEqual(rules(), before)
        engine.executeOption(try XCTUnwrap(cards[0].options.first), onCardID: cards[0].id)
        XCTAssertTrue(rules().hasSuffix("\n- [ALLOW] run tests - [ALLOW] deploy\n"), rules())
        XCTAssertFalse(engine.pendingCards.contains { card in cards.contains { $0.id == card.id } })
    }

    // MARK: The tool itself

    /// Runs the real MCP script against the real socket, as Codex or Claude would.
    func testTheToolsReachTheAppAndBack() throws {
        final class Box: @unchecked Sendable { var requests = [MasterControlRequest]() }
        let box = Box(), socket = "/tmp/pulse-mcp-\(UUID().uuidString.prefix(8))"
        let server = MasterSocketServer(socketPath: socket, handler: { _ in HookGateResponse(action: "noop", reason: nil, ruleSource: "test", shadowOnly: true) },
                                        controlHandler: { request, _ in box.requests.append(request); return .init(ok: true, status: "executed", message: "ok", approvalId: nil, payloadJSON: #"{"seen":true}"#) })
        XCTAssertTrue(server.start())
        defer { server.stop() }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [MasterMCPServer.ensureInstalled(in: home)]
        process.environment = ["AGENT_PULSE_CONTROL_TOKEN": server.controlToken, "AGENT_PULSE_SOCKET": socket]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        let calls = [#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#,
                     #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"find_sessions","arguments":{"query":"429","project":"shop","status":"idle"}}}"#,
                     #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"read_session","arguments":{"session_id":"claude-a","before":4,"around":0}}}"#,
                     #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"get_pulse_state","arguments":{"include":["memory"]}}}"#]
        input.fileHandleForWriting.write(Data((calls.joined(separator: "\n") + "\n").utf8))
        try input.fileHandleForWriting.close()
        let answers = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n")
        process.waitUntilExit()
        XCTAssertEqual(answers.count, 4)
        let list = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(answers[0].utf8)) as? [String: Any])
        let names = ((list["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
        XCTAssertEqual(Set(names ?? []), Set(MasterCodex.tools), "Codex approves the tools by name")
        XCTAssertEqual(box.requests.map(\.command), ["find_sessions", "read_session", "get_state"])
        XCTAssertEqual([box.requests[0].query, box.requests[0].project, box.requests[0].status], ["429", "shop", "idle"])
        XCTAssertEqual(box.requests[1].sessionId, "claude-a")
        XCTAssertEqual([box.requests[1].before, box.requests[1].around], [4, 0])
        XCTAssertEqual(box.requests[2].include, ["memory"])
    }

    func testMemoryAndRulesAreGivenOnRequest() throws {
        engine.database.appendMemoryNote("Prefers short answers")
        func state(_ include: [String]) throws -> String { try XCTUnwrap(engine.handleControlRequest(request("get_state", ["include": include])).payloadJSON) }
        XCTAssertFalse(try state([]).contains("Prefers short answers"))
        XCTAssertTrue(try state(["memory"]).contains("Prefers short answers"))
        XCTAssertTrue(try state(["policy"]).contains("Policy"))
        XCTAssertFalse(try state(["memory", "policy"]).contains(home.path))
    }
}
