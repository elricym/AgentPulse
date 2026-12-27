import Foundation
import XCTest
@testable import AgentPulse

final class NativeRunnerTests: XCTestCase {
    private static let id = "22222222-0000-4000-8000-000000000002"
    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var items = [NativeRunner.Event]()
        func add(_ event: NativeRunner.Event) { lock.withLock { items.append(event) } }
        var value: [NativeRunner.Event] { lock.withLock { items } }
    }
    private var directory: URL!
    private var executable: URL { directory.appendingPathComponent("fixture") }
    private var requests: String { (try? String(contentsOf: directory.appendingPathComponent("requests"), encoding: .utf8)) ?? "" }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    private func fixture(_ script: String) throws {
        try ("#!/bin/sh\nset -eu\n" + script + "\n").write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    // Fake both providers on the real pipe transport. No model, network or personal transcript access.
    private func codex(_ script: String, resume: Bool = false, initialError: Bool = false, duringSetup: String = "") throws {
        let thread = #"{"id":"\#(Self.id)","cwd":"\#(directory.path)","ephemeral":false}"#
        let response = initialError ? #""error":{"code":-32600,"message":"thread already has an active writer"}"# :
            #""result":{"thread":\#(thread),"approvalPolicy":"never","sandbox":{"type":"readOnly"}}"#
        try fixture(#"""
        next() { IFS= read -r req; printf '%s\n' "$req" >> requests; }
        next
        printf '%s\n' '{"id":1,"result":{}}'
        next
        next
        printf '%s\n' '{"id":2,"result":{"config":{"mcp_servers":{"example":{}}}}}'
        \#(duringSetup)
        \#(resume ? "next\nprintf '%s\\n' '{\"id\":3,\"result\":{\"thread\":\(thread)}}'" : "")
        next
        printf '%s\n' '{"id":\#(resume ? 4 : 3),\#(response)}'
        \#(script)
        """#)
    }

    private func run(provider: String = "codex", sessionID: String? = nil, timeout: TimeInterval = 4,
                     expectedFile: NativeFile? = nil, _ handler: @escaping NativeRunner.Handler = { _ in }) async throws {
        try await NativeRunner.run(executable: executable.path, provider: provider, cwd: directory.path,
                                   sessionID: sessionID, prompt: "hi\nthere", model: "example/sample-model",
                                   timeout: timeout, expectedFile: expectedFile, onEvent: handler)
    }

    func testCodexNewCorrelatesEarlyEventsAndReleases() async throws {
        try codex(#"""
        next
        printf '%s\n' '{"method":"turn/completed","params":{"threadId":"\#(Self.id)","turn":{"id":"other","status":"failed"}}}'
        printf '%s\n' '{"method":"item/completed","params":{"threadId":"\#(Self.id)","turnId":"t","item":{"type":"userMessage"}}}'
        printf '%s\n' '{"method":"item/agentMessage/delta","params":{"threadId":"\#(Self.id)","turnId":"t","itemId":"a","delta":"答"}}'
        printf '%s\n' '{"id":4,"result":{"turn":{"id":"t"}}}'
        printf '%s\n' '{"method":"item/completed","params":{"threadId":"\#(Self.id)","turnId":"t","item":{"type":"agentMessage","text":"答案"}}}'
        printf '%s\n' '{"method":"turn/completed","params":{"threadId":"\#(Self.id)","turn":{"id":"t","status":"completed"}}}'
        next
        """#)
        let events = Events()
        try await run { events.add($0) }
        XCTAssertEqual(events.value, [.opened(Self.id), .accepted("t"), .delivered("t"), .text("答"), .text("答案"), .completed("答案")])
        let frames = try requests.split(separator: "\n").map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? NativeRunner.JSON) }
        XCTAssertEqual(frames.compactMap { $0["method"] as? String }, ["initialize", "initialized", "config/read", "thread/start", "turn/start", "thread/unsubscribe"])
        let start = try XCTUnwrap(frames.first { $0["method"] as? String == "thread/start" }?["params"] as? NativeRunner.JSON)
        XCTAssertEqual(start["model"] as? String, "example/sample-model")
        XCTAssertEqual(start["sandbox"] as? String, "read-only")
        XCTAssertEqual(start["threadSource"] as? String, "user")
        let servers = (start["config"] as? NativeRunner.JSON)?["mcp_servers"] as? [String: [String: Bool]]
        XCTAssertEqual(servers?["example"]?["enabled"], false)
    }

    func testCodexBusyNeverFallsBackToNewThread() async throws {
        try codex("", resume: true, initialError: true)
        do { try await run(sessionID: Self.id); XCTFail("Expected writer conflict") }
        catch NativeRunner.Failure.busy {}
        XCTAssertTrue(requests.contains(Self.id))
        XCTAssertFalse(requests.contains("\"input\""))
    }

    func testMismatchedReadNeverResumes() async throws {
        try codex("", resume: true)
        do { try await run(sessionID: UUID().uuidString); XCTFail("Expected session mismatch") }
        catch NativeRunner.Failure.failed {}
        XCTAssertEqual(requests.split(separator: "\n").count, 4)
    }

    func testUnconfirmedDisconnectAfterAcceptanceIsUnknown() async throws {
        try codex(#"""
        next
        printf '%s\n' '{"id":4,"result":{"turn":{"id":"t"}}}'
        """#)
        let events = Events()
        do { try await run { events.add($0) }; XCTFail("No completion") }
        catch NativeRunner.Failure.unknown {}
        XCTAssertEqual(events.value, [.opened(Self.id), .accepted("t")])
    }

    func testApprovalRequestFailsClosed() async throws {
        try codex(#"""
        next
        printf '%s\n' '{"id":4,"result":{"turn":{"id":"t"}}}'
        printf '%s\n' '{"id":45,"method":"item/commandExecution/requestApproval","params":{}}'
        next
        """#)
        do { try await run(); XCTFail("Approval must not be granted") }
        catch NativeRunner.Failure.unknown {}
        XCTAssertTrue(requests.contains("-32601"))
        XCTAssertFalse(requests.contains("\"accept\""))
    }

    func testCancelWaitsForDeliveryAndChecksInterruptedEvent() async throws {
        try codex(#"""
        next
        printf '%s\n' '{"id":4,"result":{"turn":{"id":"t"}}}'
        sleep 0.2
        printf '%s\n' '{"method":"item/completed","params":{"threadId":"\#(Self.id)","turnId":"t","item":{"type":"userMessage"}}}'
        next
        printf '%s\n' '{"id":-1,"result":{}}'
        printf '%s\n' '{"method":"turn/completed","params":{"threadId":"\#(Self.id)","turn":{"id":"t","status":"interrupted"}}}'
        """#)
        let accepted = expectation(description: "provider acknowledgement")
        let task = Task { try await run { if case .accepted = $0 { accepted.fulfill() } } }
        await fulfillment(of: [accepted], timeout: 2)
        task.cancel()
        do { try await task.value; XCTFail("Expected explicit interrupt") }
        catch NativeRunner.Failure.stopped {}
        let last = try XCTUnwrap(requests.split(separator: "\n").last)
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(last.utf8)) as? NativeRunner.JSON)
        XCTAssertEqual(request["method"] as? String, "turn/interrupt")
        XCTAssertEqual(request["params"] as? [String: String], ["threadId": Self.id, "turnId": "t"])
    }

    func testClaudeResumesExactlyAndEmitsOnlyVisibleText() async throws {
        try fixture(#"""
        printf '%s\n' "$@" > requests
        cat > message
        printf '%s\n' '{"type":"system","session_id":"\#(Self.id)","subtype":"init"}'
        printf '%s\n' '{"type":"user","session_id":"\#(Self.id)","isReplay":true,"uuid":"old"}'
        /usr/bin/sed 's/^{/{"isReplay":true,/' message
        printf '%s\n' '{"type":"stream_event","session_id":"\#(Self.id)","event":{"delta":{"type":"thinking_delta","thinking":"hidden"}}}'
        printf '%s\n' '{"type":"stream_event","session_id":"\#(Self.id)","event":{"delta":{"type":"text_delta","text":"ok"}}}'
        printf '%s\n' '{"type":"result","session_id":"\#(Self.id)","subtype":"success","is_error":false,"result":"ok"}'
        """#)
        let events = Events()
        let stamp = try transcript(claude: true)
        try await run(provider: "claude", sessionID: Self.id, expectedFile: stamp) { events.add($0) }
        XCTAssertTrue(requests.contains("--resume\n\(Self.id)\n"))
        XCTAssertFalse(requests.contains("hi\nthere"))
        XCTAssertTrue(requests.contains("--tools\n\n--strict-mcp-config"))
        let input = try Data(contentsOf: directory.appendingPathComponent("message"))
        let message = try XCTUnwrap(JSONSerialization.jsonObject(with: input) as? NativeRunner.JSON)
        let uuid = try XCTUnwrap(message["uuid"] as? String)
        XCTAssertEqual(events.value, [.opened(Self.id), .accepted(uuid), .delivered(uuid), .text("ok"), .completed("ok")])
    }

    func testClaudeCanConfirmStoredInputBeforeDelayedReplay() async throws {
        let stamp = try transcript(claude: true)
        try fixture(#"""
        cat > message
        /usr/bin/sed 's/"session_id"/"sessionId"/' message >> \#(Self.id).jsonl
        sleep 1
        printf '%s\n' '{"type":"result","session_id":"\#(Self.id)","subtype":"success","is_error":false,"result":"ok"}'
        """#)
        let events = Events()
        try await run(provider: "claude", sessionID: Self.id, expectedFile: stamp) { events.add($0) }
        let data = try Data(contentsOf: directory.appendingPathComponent("message"))
        let message = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NativeRunner.JSON)
        let id = try XCTUnwrap(message["uuid"] as? String)
        XCTAssertEqual(events.value, [.opened(Self.id), .accepted(id), .delivered(id), .completed("ok")])
        XCTAssertFalse(NativeRunner.claudeRecordedInput(after: stamp, sessionID: Self.id, messageID: "old", prompt: "hi\nthere"))
        XCTAssertFalse(NativeRunner.claudeRecordedInput(after: stamp, sessionID: Self.id, messageID: id, prompt: "other"))
    }

    func testClaudeDetectsLiveProcessAndIgnoresStalePid() throws {
        let path = directory.appendingPathComponent("fixture.json")
        func write(_ pid: Int32) throws {
            try JSONSerialization.data(withJSONObject: ["pid": pid, "sessionId": Self.id] as NativeRunner.JSON).write(to: path)
        }
        try write(getpid())
        XCTAssertTrue(NativeRunner.hasClaudeWriter(Self.id, root: directory))
        XCTAssertFalse(NativeRunner.hasClaudeWriter(UUID().uuidString, root: directory))
        try write(Int32.max)
        XCTAssertFalse(NativeRunner.hasClaudeWriter(Self.id, root: directory))
    }

    func testClaudeUnexpectedForkCannotConfirmAReply() async throws {
        try fixture(#"""
        printf '%s\n' "$@" > requests
        cat > message
        printf '%s\n' '{"type":"result","session_id":"\#(Self.id)","subtype":"success","is_error":false,"result":"from another session"}'
        """#)
        let events = Events()
        do { try await run(provider: "claude") { events.add($0) }; XCTFail("Expected mismatched identity") }
        catch NativeRunner.Failure.unknown {}
        XCTAssertTrue(requests.contains("--session-id\n"))
        XCTAssertFalse(requests.contains("--resume"))
        XCTAssertTrue(events.value.isEmpty)
    }

    func testTimeoutAfterSendIsUnknownAndReapsProcess() async throws {
        try codex(#"""
        next
        echo $$ > child.pid
        printf '%s\n' '{"id":4,"result":{"turn":{"id":"t"}}}'
        while IFS= read -r req; do :; done
        """#)
        do { try await run(timeout: 1); XCTFail("Unconfirmed turn must time out") }
        catch NativeRunner.Failure.unknown {}
        let path = directory.appendingPathComponent("child.pid")
        let pid = try XCTUnwrap(Int32(String(contentsOf: path, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testRejectsAmbiguousResumeBeforeLaunch() async throws {
        try fixture("echo launched > requests")
        do { try await run(sessionID: "last"); XCTFail("Must require a native UUID") }
        catch NativeRunner.Failure.failed {}
        XCTAssertTrue(requests.isEmpty)
    }

    private func transcript(claude: Bool) throws -> NativeFile {
        let name = (claude ? "" : "rollout-") + Self.id + ".jsonl"
        let file = directory.appendingPathComponent(name)
        try "{}\n".write(to: file, atomically: true, encoding: .utf8)
        return try XCTUnwrap(NativeFile(file.path))
    }

    func testCodexRejectsChangeDuringInitializationBeforeResume() async throws {
        let stamp = try transcript(claude: false)
        try codex("", resume: true, duringSetup: "echo updated >> rollout-\(Self.id).jsonl")
        do { try await run(sessionID: Self.id, expectedFile: stamp); XCTFail("Expected stale selection") }
        catch NativeRunner.Failure.failed(let reason) { XCTAssertTrue(reason.contains("已变化")) }
        XCTAssertEqual(requests.split(separator: "\n").count, 4)
    }

    func testCodexResumeMayAppendItsOwnSettings() async throws {
        let stamp = try transcript(claude: false)
        try codex(#"""
        echo settings >> rollout-\#(Self.id).jsonl
        next
        printf '%s\n' '{"id":5,"result":{"turn":{"id":"t"}}}'
        printf '%s\n' '{"method":"turn/completed","params":{"threadId":"\#(Self.id)","turn":{"id":"t","status":"completed","items":[{"type":"agentMessage","text":"ok"}]}}}'
        """#, resume: true)
        let events = Events()
        try await run(sessionID: Self.id, expectedFile: stamp) { events.add($0) }
        XCTAssertEqual(events.value, [.opened(Self.id), .accepted("t"), .completed("ok")])
    }

    func testClaudeRejectsReplacementBeforeWritingPrompt() async throws {
        let stamp = try transcript(claude: true)
        try "[]\n".write(toFile: stamp.path, atomically: true, encoding: .utf8)
        try fixture("cat > requests")
        do { try await run(provider: "claude", sessionID: Self.id, expectedFile: stamp); XCTFail("Expected stale selection") }
        catch NativeRunner.Failure.failed(let reason) { XCTAssertTrue(reason.contains("已变化")) }
        XCTAssertTrue(requests.isEmpty)
    }
}
