import Foundation
import XCTest
@testable import AgentPulse

final class NativeHistoryTests: XCTestCase {
    let uuid = "abcdecaf-0000-4000-8000-000000000000"
    private var home: URL!
    private var project: String { nativePath(home.path) }
    private var transcript: URL { home.appendingPathComponent(".claude/projects/sandbox/\(uuid).jsonl") }

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: home) }

    private func row(_ provider: String) -> NativeSession {
        .init(id: "\(provider)-\(uuid)", provider: provider, nativeID: uuid, cwd: project, title: "test", updatedAt: Date())
    }

    private var claude: String {
        """
        {"sessionId":"\(uuid)","cwd":"\(project)","uuid":"1","type":"user","message":{"content":"first"}}
        {"sessionId":"\(uuid)","cwd":"\(project)","uuid":"2","parentUuid":"1","type":"assistant","message":{"stop_reason":"end_turn","content":[{"type":"thinking","text":"hidden"},{"type":"text","text":"one"}]}}
        """
    }

    func testClaudeAppendAcrossSplitRecordAndRewind() throws {
        var projection = NativeTranscript()
        var data = Data((claude + "\n").utf8)
        try data.write(to: transcript)
        func read() -> NativeSession {
            var session = row("claude")
            session.file = NativeFile(transcript.path)
            projection.update(data, into: &session)
            return session
        }
        XCTAssertEqual(read().messages.map(\.text), ["first", "one"])
        let split = Data("""
        {"sessionId":"\(uuid)","cwd":"\(project)","uuid":"3","parentUuid":"1","type":"assistant","message":{"stop_reason":"end_turn","content":"新回复"}}
        """.utf8)
        let cursor = projection.offset
        let writer = try FileHandle(forWritingTo: transcript)
        defer { try? writer.close() }
        try writer.seekToEnd()
        let cut = try XCTUnwrap(split.firstIndex(of: 0xe6)) + 1
        try writer.write(contentsOf: split.prefix(cut))
        data += split.prefix(cut)
        let pending = read()
        XCTAssertFalse(pending.canReply)
        XCTAssertEqual(projection.offset, cursor)
        XCTAssertEqual(pending.messages.map(\.text), ["first", "one"])
        try writer.write(contentsOf: split.dropFirst(cut))
        data += split.dropFirst(cut)
        let resumed = read()
        XCTAssertTrue(resumed.canReply)
        XCTAssertEqual(resumed.messages.map(\.text), ["first", "新回复"])
        data = Data(claude.replacingOccurrences(of: "one", with: "two").utf8)
        try data.write(to: transcript, options: .atomic)
        XCTAssertEqual(read().messages.map(\.text), ["first", "two"])
    }

    func testCodexIgnoresOtherThreadsAndRestoresStateOnRollback() {
        let input = """
        {"type":"session_meta","payload":{"id":"\(uuid)","cwd":"\(project)"}}
        {"type":"event_msg","payload":{"type":"task_started","turn_id":"1"}}
        {"type":"event_msg","payload":{"type":"item_completed","thread_id":"\(uuid)","turn_id":"1","item":{"type":"UserMessage","id":"u","content":[{"type":"text","text":"问题"}]}}}
        {"type":"event_msg","payload":{"type":"item_completed","thread_id":"other","turn_id":"1","item":{"type":"AgentMessage","id":"other","content":"wrong"}}}
        {"type":"event_msg","payload":{"type":"item_completed","thread_id":"\(uuid)","turn_id":"1","item":{"type":"AgentMessage","id":"a","content":"答案"}}}
        {"type":"event_msg","payload":{"type":"task_complete","turn_id":"1","last_agent_message":"答案"}}
        {"type":"event_msg","payload":{"type":"task_started","turn_id":"2"}}
        {"type":"event_msg","payload":{"type":"item_completed","thread_id":"\(uuid)","turn_id":"2","item":{"type":"UserMessage","id":"b","content":"继续"}}}
        {"type":"event_msg","payload":{"type":"turn_aborted","turn_id":"2"}}
        """
        var session = row("codex")
        var parser = NativeTranscript()
        parser.update(Data(input.utf8), into: &session)
        XCTAssertEqual(session.state, "已停止")
        XCTAssertEqual(session.messages.map(\.text), ["问题", "答案", "继续"])
        let rollback = input + "\n" + #"{"type":"event_msg","payload":{"type":"thread_rolled_back","num_turns":1}}"#
        parser.update(Data(rollback.utf8), into: &session)
        XCTAssertEqual(session.state, "已完成")
        XCTAssertEqual(session.messages.map(\.text), ["问题", "答案"])
        XCTAssertTrue(session.canReply)
    }

    @MainActor func testDiscoveryExternalChangeStaleActionAndDeletion() async throws {
        try claude.write(to: transcript, atomically: true, encoding: .utf8)
        let history = NativeHistory(home: home, environment: [:])
        let registry = NativeSessions(directory: home, history: history)
        registry.share([project])
        await registry.reload()
        let first = try XCTUnwrap(registry.sessions.first)
        XCTAssertTrue(first.canReply)
        let entries = registry.mobileEntries([first, first])
        XCTAssertEqual(entries.map(\.Body), ["one"])
        XCTAssertEqual(entries.first?.CanStop, false)
        let reply = MobileBridge.Request(Action: "reply", ID: first.mobileID, Text: "stale", Option: "")
        XCTAssertFalse(registry.handleMobile(reply, root: "/").Error.isEmpty)
        try claude.replacingOccurrences(of: "one", with: "two").write(to: transcript, atomically: true, encoding: .utf8)
        let fresh = await history.validate(first)
        XCTAssertFalse(fresh)
        await registry.reload()
        let second = try XCTUnwrap(registry.sessions.first)
        XCTAssertEqual(second.id, first.id)
        XCTAssertNotEqual(second.mobileID, first.mobileID)
        XCTAssertEqual(second.messages.last?.text, "two")
        XCTAssertFalse(registry.handleMobile(reply, root: project).Error.isEmpty)
        try FileManager.default.removeItem(at: transcript)
        await registry.reload()
        XCTAssertTrue(registry.sessions.isEmpty)
    }

    @MainActor func testRefusesUnknownResumeAndWrongProjectBeforeStarting() {
        let registry = NativeSessions(directory: home)
        XCTAssertThrowsError(try registry.send(provider: "codex", cwd: project, sessionID: uuid, prompt: "hi"))
        let command = MobileBridge.Request(Action: "nativeNew", ID: "/", Text: "hi", Option: "codex")
        XCTAssertFalse(registry.handleMobile(command, root: project).Error.isEmpty)
        XCTAssertTrue(registry.sessions.isEmpty)
    }
}
