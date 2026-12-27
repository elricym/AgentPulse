import XCTest
@testable import AgentPulse

/// Talks to a stand-in for `codex` over real pipes. No model, network or personal session is used.
final class MasterCodexTests: XCTestCase {
    private static let id = "22222222-0000-4000-8000-000000000002"
    private var folder: URL!
    private var tool: URL { folder.appendingPathComponent("codex") }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "model = \"a\"\n".write(to: folder.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        // Each message says what to do. `log` gets one line per process, and one per request.
        try #"""
        #!/usr/bin/python3 -I
        import json, os, sys, time
        folder = os.path.dirname(os.path.realpath(__file__))
        def log(x): open(folder + "/log", "a").write(json.dumps(x) + "\n")
        def say(x): print(json.dumps(x), flush=True)
        log({"start": sys.argv[1:], "pid": os.getpid(), "master": os.environ.get("AGENT_PULSE_MASTER")})
        if sys.argv[1] == "exec":
            say({"type": "thread.started", "thread_id": "\#(Self.id)"})
            if sys.argv[-1] != "says nothing": say({"type": "item.completed", "item": {"type": "agent_message", "text": "turn.completed" if sys.argv[-1] == "names the end" else "first"}})
            if sys.argv[-1] == "names the end": time.sleep(0.4); say({"type": "item.completed", "item": {"type": "agent_message", "text": "the real answer"}})
            if sys.argv[-1] != "never ends": say({"type": "turn.completed", "usage": {}})
            time.sleep(30)
        turns = 0
        for line in sys.stdin:
            r = json.loads(line); log(r); m, p = r.get("method"), r.get("params") or {}
            if "id" not in r or m is None: continue
            result = {}
            if m == "config/read": result = {"config": {"mcp_servers": {"mine": {"command": "x"}}}}
            if m == "thread/fork": result = {"thread": {"id": "branch-%d" % r["id"], "ephemeral": True}, "approvalPolicy": "never", "sandbox": {"type": "readOnly"}}
            if m == "thread/compact/start": note = lambda t, s: say({"method": "turn/completed", "params": {"threadId": t, "turn": {"id": "c", "status": s}}}); say({"id": r["id"], "result": {}}); note("other", "failed"); note(p["threadId"], "failed" if os.path.exists(folder + "/full") else "completed"); continue
            if m == "thread/resume": result = {"thread": {"id": p["threadId"]}, "approvalPolicy": "never", "sandbox": {"type": folder and "readOnly"}}
            if m != "turn/start": say({"id": r["id"], "result": result}); continue
            turns += 1; t = "t%d" % turns; text = p["input"][0]["text"]
            def note(method, **x): say({"method": method, "params": {"threadId": p["threadId"], **x}})
            def answer(text, phase=None): note("item/completed", turnId=t, item={"type": "agentMessage", "text": text, "phase": phase})
            if text == "early": answer("early answer")
            say({"id": r["id"], "result": {"turn": {"id": t}}})
            if text == "hang": continue
            if text == "crash": os._exit(1)
            if text == "ask": say({"id": 99, "method": "item/commandExecution/requestApproval", "params": {}})
            if text == "stale": note("turn/completed", turn={"id": "old", "status": "failed"})
            note("thread/tokenUsage/updated", turnId=t, tokenUsage={"last": {"inputTokens": 1234}})
            if text not in ("early", "silent"): answer("thinking", "commentary"); answer("answer %d" % turns)
            note("turn/completed", turn={"id": t, "status": "failed" if text == "fail" else "completed", "error": {"message": "out of credits"}})
            if text == "die later": os._exit(0)
        """#.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private var log: [[String: Any]] {
        ((try? String(contentsOf: folder.appendingPathComponent("log"), encoding: .utf8)) ?? "").split(separator: "\n")
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }
    private var pids: [Int32] { log.compactMap { $0["pid"] as? Int }.map(Int32.init) }
    private func requests(_ method: String) -> [[String: Any]] { log.filter { $0["method"] as? String == method }.compactMap { $0["params"] as? [String: Any] } }
    private func codex(idleLimit: TimeInterval = 60) -> MasterCodex { MasterCodex(environment: ["CODEX_HOME": folder.path], idleLimit: idleLimit) }
    private func input(timeout: TimeInterval = 5, session: String? = nil, prompt: String = "") -> LocalCLIBrain.HarnessTurnInput {
        .init(promptBody: prompt, workspaceDir: folder.path, mcpScriptPath: "/pulse.py", socketPath: "/pulse.sock", controlToken: "secret-token",
              model: "m", existingSessionID: session, hasPreviousTurn: true, timeout: timeout)
    }
    private func say(_ text: String, to codex: MasterCodex, in thread: String = MasterCodexTests.id, timeout: TimeInterval = 5) throws -> String {
        try codex.reply(to: text, in: thread, executable: tool.path, input: input(timeout: timeout)).text
    }
    private func waitUntilGone(_ pid: Int32) -> Bool {
        for _ in 0..<150 where kill(pid, 0) == 0 { usleep(20_000) }
        return kill(pid, 0) != 0
    }

    func testTurnsShareOneServerThatHasOnlyPulseTools() throws {
        let codex = codex()
        XCTAssertEqual(try say("hi", to: codex), "answer 1")
        XCTAssertEqual(try say("again", to: codex), "answer 2")
        XCTAssertEqual(pids.count, 1)
        XCTAssertEqual(requests("turn/start").map { $0["model"] as? String }, ["m", "m"])
        XCTAssertTrue(LocalCLIBrain.isActiveBrainPID(pids[0]), "The scanner must not list Pulse's own server as a session")

        let resumes = requests("thread/resume")
        XCTAssertEqual(resumes.count, 1)
        XCTAssertEqual(resumes[0]["sandbox"] as? String, "read-only")
        let servers = try XCTUnwrap((resumes[0]["config"] as? [String: Any])?["mcp_servers"] as? [String: [String: Any]])
        XCTAssertEqual(servers["mine"]?["enabled"] as? Bool, false)
        XCTAssertEqual((servers["agent_pulse"]?["env"] as? [String: String])?["AGENT_PULSE_CONTROL_TOKEN"], "secret-token")
        XCTAssertEqual((servers["agent_pulse"]?["tools"] as? [String: Any])?.count, MasterCodex.tools.count)
        XCTAssertFalse("\(log[0]["start"] ?? "")".contains("secret-token"), "Any process can read another one's arguments")
        XCTAssertEqual(log[0]["master"] as? String, "1", "Hooks skip a process with this flag")

        codex.stop()
        XCTAssertTrue(waitUntilGone(pids[0]))
    }

    func testAReviewWorksOnABranchThatIsDropped() throws {
        let codex = codex()
        _ = try say("hi", to: codex)
        var review = input()
        review.branches = true
        let answer = try codex.reply(to: "judge", in: Self.id, executable: tool.path, input: review)
        XCTAssertEqual(answer.text, "answer 2")
        XCTAssertEqual(answer.contextTokens, 1234)
        let fork = try XCTUnwrap(requests("thread/fork").first)
        XCTAssertEqual(fork["threadId"] as? String, Self.id)
        XCTAssertEqual(fork["ephemeral"] as? Bool, true, "It must not show up among the user's sessions")
        XCTAssertEqual(fork["sandbox"] as? String, "read-only")
        let branch = try XCTUnwrap(requests("turn/start").last?["threadId"] as? String)
        XCTAssertTrue(branch.hasPrefix("branch-"))
        XCTAssertEqual(requests("thread/unsubscribe").map { $0["threadId"] as? String }, [branch])
        _ = try say("on", to: codex)
        XCTAssertEqual(requests("turn/start").last?["threadId"] as? String, Self.id)
        XCTAssertEqual(requests("thread/resume").count, 1, "The conversation stayed open meanwhile")
    }

    func testNewsIsAddedWithoutAskingTheModel() throws {
        let codex = codex()
        try codex.update(Self.id, adding: "[LOG]", shorten: false, executable: tool.path, input: input())
        let item = try XCTUnwrap((requests("thread/inject_items").first?["items"] as? [[String: Any]])?.first)
        XCTAssertEqual(item["role"] as? String, "assistant")
        XCTAssertTrue("\(item)".contains("[LOG]"))
        XCTAssertTrue(requests("thread/compact/start").isEmpty)
        try codex.update(Self.id, adding: "", shorten: true, executable: tool.path, input: input())
        XCTAssertEqual(requests("thread/inject_items").count, 1)
        XCTAssertEqual(requests("thread/compact/start").count, 1)
        XCTAssertTrue(requests("turn/start").isEmpty)
        XCTAssertEqual(pids.count, 1)

        try Data().write(to: folder.appendingPathComponent("full"))
        XCTAssertNoThrow(try codex.update(Self.id, adding: "more", shorten: true, executable: tool.path, input: input()), "The news is in, so it must not be told again")
        XCTAssertEqual(requests("thread/inject_items").count, 2)
        XCTAssertThrowsError(try codex.update(Self.id, adding: "more", shorten: false, executable: "/nowhere", input: input()))
    }

    func testAnotherConversationLeavesTheFirst() throws {
        let codex = codex(), other = UUID().uuidString
        _ = try say("hi", to: codex)
        XCTAssertEqual(try say("hi", to: codex, in: other), "answer 2")
        XCTAssertEqual(requests("thread/unsubscribe").map { $0["threadId"] as? String }, [Self.id])
        XCTAssertEqual(requests("thread/resume").map { $0["threadId"] as? String }, [Self.id, other])
        XCTAssertEqual(pids.count, 1)
    }

    func testOnlyTheFinalAnswerOfThisTurnCounts() throws {
        let codex = codex()
        XCTAssertEqual(try say("early", to: codex), "early answer", "An answer may arrive before the turn is confirmed")
        XCTAssertEqual(try say("stale", to: codex), "answer 2")
        XCTAssertEqual(try say("ask", to: codex), "answer 3")
        // The stand-in ends the turn without waiting for the refusal, and writes it down when it gets to it.
        for _ in 0..<100 where !log.contains(where: { $0["error"] != nil }) { usleep(20_000) }
        XCTAssertEqual(log.compactMap { ($0["error"] as? [String: Any])?["code"] as? Int }, [-32601], "Pulse never approves for the user")
        XCTAssertThrowsError(try say("silent", to: codex))
    }

    func testAFailedTurnIsNotSentAgainAndTheNextOneWorks() throws {
        let codex = codex()
        XCTAssertThrowsError(try say("fail", to: codex)) { XCTAssertTrue($0.localizedDescription.contains("out of credits")) }
        XCTAssertThrowsError(try say("crash", to: codex))
        XCTAssertEqual(try say("hi", to: codex), "answer 1")
        XCTAssertEqual(requests("turn/start").count, 3)
        XCTAssertEqual(pids.count, 3)
        XCTAssertTrue(waitUntilGone(pids[0]))
        XCTAssertFalse(LocalCLIBrain.isActiveBrainPID(pids[0]))
    }

    func testAServerThatEndedOrHasOldSettingsIsReplaced() throws {
        let codex = codex()
        XCTAssertEqual(try say("die later", to: codex), "answer 1")
        XCTAssertTrue(waitUntilGone(pids[0]))
        XCTAssertEqual(try say("hi", to: codex), "answer 1")
        XCTAssertEqual(pids.count, 2)
        try "model = \"another\"\n".write(to: folder.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try say("hi", to: codex), "answer 1")
        XCTAssertEqual(pids.count, 3)
    }

    func testATurnEndsAtItsTimeLimitAndWhenTheAppQuits() throws {
        let codex = codex()
        let began = Date()
        XCTAssertThrowsError(try say("hang", to: codex, timeout: 1))
        XCTAssertLessThan(Date().timeIntervalSince(began), 4)
        XCTAssertTrue(waitUntilGone(pids[0]))

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { codex.stop() }
        let again = Date()
        XCTAssertThrowsError(try say("hang", to: codex, timeout: 20))
        XCTAssertLessThan(Date().timeIntervalSince(again), 4)
        XCTAssertTrue(waitUntilGone(pids[1]))
    }

    func testAnIdleServerCloses() throws {
        let codex = codex(idleLimit: 0.3)
        _ = try say("hi", to: codex)
        XCTAssertTrue(waitUntilGone(pids[0]))
        XCTAssertEqual(try say("hi", to: codex), "answer 1")
        XCTAssertEqual(pids.count, 2)
    }

    /// `codex exec` runs the first turn. It answers long before it exits.
    /// Pulse once waited forever for a server that had already ended, because the system had missed its exit.
    func testClosingAlwaysReturns() throws {
        for (script, limit) in [("1", 1.0), ("sleep 30", 2), ("$SIG{TERM} = 'IGNORE'; sleep 30", 3.5)] {
            let child = NativeChild(timeout: 5)
            try child.start("/usr/bin/perl", URL(fileURLWithPath: "/"), ["-e", script], codex: false)
            let pid = child.pid, began = Date()
            child.close()
            XCTAssertLessThan(Date().timeIntervalSince(began), limit, script)
            XCTAssertEqual(kill(pid, 0), -1, "It is gone: " + script)
        }
    }

    func testTheFirstTurnDoesNotWaitForTheProcessToExit() throws {
        let brain = LocalCLIBrain()
        let began = Date()
        let output = try XCTUnwrap(brain.runPersistentMasterTurn(input: input(timeout: 20, prompt: "hi"), preferredBackend: .codex, executable: tool.path))
        XCTAssertLessThan(Date().timeIntervalSince(began), 5)
        XCTAssertEqual(output.reply, "first")
        XCTAssertEqual(output.sessionID, Self.id)
        XCTAssertTrue(waitUntilGone(pids[0]))
        XCTAssertNil(brain.runPersistentMasterTurn(input: input(timeout: 8, prompt: "never ends"), preferredBackend: .codex, executable: tool.path))
        let named = brain.runPersistentMasterTurn(input: input(timeout: 20, prompt: "names the end"), preferredBackend: .codex, executable: tool.path)
        XCTAssertEqual(named?.reply, "the real answer", "A message that names the event does not end the turn")
        XCTAssertNil(brain.runPersistentMasterTurn(input: input(timeout: 20, prompt: "says nothing"), preferredBackend: .codex, executable: tool.path), "Events are not an answer")
    }
}
