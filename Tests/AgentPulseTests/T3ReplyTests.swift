import Foundation
import SQLite3
import XCTest
@testable import AgentPulse

/// Replies to a session that T3 Code runs, from the card to the `t3` command. The command is a stand-in.
@MainActor final class T3ReplyTests: XCTestCase {
    private let sid = "22222222-0000-4000-8000-000000000001"
    private var root = URL(fileURLWithPath: "/"), project = "", transcript = URL(fileURLWithPath: "/")
    private var native: NativeSessions!

    override func setUp() async throws {
        root = URL(fileURLWithPath: nativePath(FileManager.default.temporaryDirectory.path)).appendingPathComponent("t3-reply-" + UUID().uuidString)
        for folder in ["work/shop", "work/other", "claude/projects/shop", "t3/bin", "t3/userdata", "codex"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        project = root.appendingPathComponent("work/shop").path
        transcript = root.appendingPathComponent("claude/projects/shop/\(sid).jsonl")
        try say([("user", "Fix the checkout", project, -600), ("assistant", "Postgres or SQLite?", project, -590)])
        try sql("""
        CREATE TABLE projection_projects(project_id, workspace_root, deleted_at, archived_at);
        CREATE TABLE orchestration_v2_projection_threads(thread_id, project_id, active_provider_thread_id, payload_json, deleted_at, archived_at);
        CREATE TABLE orchestration_v2_projection_provider_threads(provider_thread_id, thread_id, driver, payload_json);
        CREATE TABLE orchestration_v2_projection_messages(thread_id, message_id, role, created_at, payload_json);
        INSERT INTO projection_projects VALUES ('p','/another',NULL,NULL);
        INSERT INTO orchestration_v2_projection_threads VALUES ('thread','p','current','{"worktreePath":"\(project)"}',NULL,NULL);
        INSERT INTO orchestration_v2_projection_provider_threads VALUES ('current','thread','claudeAgent','{"nativeThreadRef":{"nativeId":"\(sid)","strength":"strong"}}');
        INSERT INTO orchestration_v2_projection_messages VALUES ('thread','first','user','\(stamp(-600))','{"text":"Fix the checkout"}');
        """)
        // Like the real command, `send` answers with a receipt once the message is in T3's own record.
        let script = root.appendingPathComponent("t3/bin/t3")
        try """
        #!/bin/sh
        if [ "$2" = show ]; then
          status=completed
          if [ -e '\(root.path)/writes' ]; then echo '{"type":"progress"}' >> '\(transcript.path)'; fi
          if [ -e '\(root.path)/running' ]; then status=running; fi
          echo '{"thread":{"threadId":"thread","archived":false,"pendingRequestCount":0,"status":"'$status'"}}'; exit
        fi
        text=$(cat)
        /usr/bin/sqlite3 '\(root.path)/t3/userdata/statev2.sqlite' "INSERT INTO orchestration_v2_projection_messages VALUES ('thread','sent','user','\(stamp(0))',json_object('text','$text'))"
        echo '{"threadId":"thread","messageId":"sent","delivery":"started"}'
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let history = NativeHistory(home: root, environment: ["CODEX_HOME": root.appendingPathComponent("codex").path,
                                                              "CLAUDE_CONFIG_DIR": root.appendingPathComponent("claude").path])
        native = NativeSessions(directory: root.appendingPathComponent("pulse"), history: history, t3: T3Delivery(root: root.appendingPathComponent("t3")))
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    func testASessionThatIsNoLongerOpenIsStillFoundInT3() async throws {
        // T3 ends an idle Claude process, and with it goes what AgentPulse knew about where the session runs.
        let label = try await deliver(card(host: nil))
        XCTAssertEqual(label, "T3 已收到")
        XCTAssertEqual(try sent(), ["Use Postgres 17."])
    }

    func testAnotherAppThatHasTheSessionIsNotOverruled() async throws {
        for host in ["Claude", "Terminal"] { await refused(card(host: host)) }
        XCTAssertEqual(try sent(), [])
    }

    func testTheAgentMayHaveChangedFolders() async throws {
        let other = root.appendingPathComponent("work/other").path
        try say([("user", "Fix the checkout", project, -600), ("assistant", "Postgres or SQLite?", other, -590)])
        for host in ["T3 Code (Beta)", nil] { _ = try await deliver(card(host: host, folder: other)); try sql("DELETE FROM orchestration_v2_projection_messages WHERE message_id='sent'") }
        // T3 has the thread in another folder than the one the session started in.
        try sql("UPDATE orchestration_v2_projection_threads SET payload_json='{\"worktreePath\":\"\(other)\"}'")
        await refused(card(host: nil, folder: other))
        XCTAssertEqual(try sent(), [])
    }

    func testWhatPulseWroteCanBeSentAfterTheSessionWentOn() async throws {
        try say([("user", "Fix the checkout", project, -600), ("assistant", "Postgres or SQLite?", project, -590),
                 ("user", "Show me both", project, -60), ("assistant", "Here they are.", project, -50)])
        try sql("INSERT INTO orchestration_v2_projection_messages VALUES ('thread','second','user','\(stamp(-60))','{\"text\":\"Show me both\"}')")
        // An answer to the old question no longer fits. A message the user confirms now does.
        await refused(card(host: "T3 Code (Beta)", draft: false, age: 300))
        _ = try await deliver(card(host: "T3 Code (Beta)", age: 300))
        XCTAssertEqual(try sent(), ["Use Postgres 17."])
    }

    func testAMessageTypedWhileSendingStopsIt() async throws {
        let target = try BackgroundReply(card: card(host: "T3 Code (Beta)"))
        try sql("INSERT INTO orchestration_v2_projection_messages VALUES ('thread','second','user','\(stamp(5))','{\"text\":\"Wait\"}')")
        do { try await native.deliver("Use Postgres 17.", target: target, stillPending: { true }) { _ in }; XCTFail("The user just wrote something else") } catch {}
        XCTAssertEqual(try sent(), [])
    }

    func testARunningSessionMayKeepWriting() async throws {
        try Data().write(to: root.appendingPathComponent("writes"))
        await refused(card(host: nil))
        try say([("user", "Fix the checkout", project, -600)])
        try Data().write(to: root.appendingPathComponent("running"))
        _ = try await deliver(card(host: nil))
        XCTAssertEqual(try sent(), ["Use Postgres 17."])
        XCTAssertTrue(try String(contentsOf: transcript, encoding: .utf8).contains("progress"))
    }

    func testThePhoneGoesByTheProjectOfTheSession() {
        let sessions = [NativeSession(id: "claude-" + sid, provider: "claude", nativeID: sid, cwd: project, title: "", updatedAt: Date())]
        XCTAssertEqual(MobileBridge.project(of: "claude-" + sid, at: "/usr", in: sessions), project)
        XCTAssertEqual(MobileBridge.project(of: "claude-unknown", at: "/usr", in: sessions), "/usr")
        XCTAssertNil(MobileBridge.project(of: nil, at: nil, in: sessions))
    }

    // MARK: Helpers

    private func card(host: String?, folder: String? = nil, draft: Bool = true, age: TimeInterval = 0) -> MasterDecisionCard {
        let date = Date().addingTimeInterval(-age)
        return MasterDecisionCard(id: "card", createdAt: date, updatedAt: date, isPulseDraft: draft ? true : nil, sessionID: "claude-" + sid, agent: .claude,
                                  projectName: "shop", eventKind: "stop", headline: "Send this?", state: .pending, hostApp: host, cwd: folder ?? project)
    }

    private func deliver(_ card: MasterDecisionCard) async throws -> String? {
        var label: String?
        try await native.deliver("Use Postgres 17.", target: BackgroundReply(card: card), stillPending: { true }) { label = try? $0.get() }
        return label
    }

    private func refused(_ card: MasterDecisionCard, line: UInt = #line) async {
        do { _ = try await deliver(card); XCTFail("Must not be sent", line: line) } catch {}
    }

    private func stamp(_ seconds: TimeInterval) -> String {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return format.string(from: Date().addingTimeInterval(seconds))
    }

    private func say(_ rows: [(role: String, text: String, folder: String, at: TimeInterval)]) throws {
        let lines = try rows.enumerated().map { n, row in
            var message: [String: Any] = ["role": row.role, "content": row.text]
            if row.role == "assistant" { message["stop_reason"] = "end_turn" }
            var line: [String: Any] = ["type": row.role, "sessionId": sid, "uuid": "\(n)", "cwd": row.folder, "timestamp": stamp(row.at), "message": message]
            if n > 0 { line["parentUuid"] = "\(n - 1)" }
            return String(decoding: try JSONSerialization.data(withJSONObject: line), as: UTF8.self)
        }
        try (lines.joined(separator: "\n") + "\n").write(to: transcript, atomically: true, encoding: .utf8)
    }

    private func open() throws -> OpaquePointer {
        var db: OpaquePointer?
        guard sqlite3_open(root.appendingPathComponent("t3/userdata/statev2.sqlite").path, &db) == SQLITE_OK, let db else { throw CocoaError(.fileReadUnknown) }
        return db
    }

    private func sql(_ text: String) throws {
        let db = try open()
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, text, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
    }

    private func sent() throws -> [String] {
        let db = try open()
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?, found = [String]()
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT json_extract(payload_json,'$.text') FROM orchestration_v2_projection_messages WHERE message_id='sent'", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW { found.append(String(cString: sqlite3_column_text(statement, 0))) }
        return found
    }
}
