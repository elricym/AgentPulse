import Foundation
import SQLite3
import XCTest
@testable import AgentPulse

final class BackgroundReplyTests: XCTestCase {
    private let sid = "22222222-0000-4000-8000-000000000001"
    private let option = MasterActionOption(id: "choice", label: "继续", kind: .reply, replyText: "精确原文")

    func testExplicitChoicesAreManualAndBoundToTheOriginalStop() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let triage = TriageEngine(database: MasterDatabase(baseDir: root))
        triage.updateAutonomyLevel(.fullAuto)
        triage.updateReplyDeliveryMode(.background)
        func choices(_ text: String, kind: String = "stop") -> MasterDecisionCard? {
            let event = TriageEngine.LiveSessionEvent(gateID: "gate", agent: .codex, eventKind: kind,
                sessionID: "codex-" + sid, cwd: "/tmp", projectName: "sample", userPrompt: nil,
                lastAssistantMessage: text, questionJSON: nil, errorMessage: nil, transcriptPath: nil,
                terminationReason: nil, createdAt: Date(), sourceExcerpt: text, holdsBlockingGate: false)
            return triage.explicitChoiceCard(for: event, workstreamID: nil)
        }
        let prompt = "给这次试用选个代号，你喜欢 A「星河」还是 B「极光」？我推荐 A。"
        let item = try XCTUnwrap(choices(prompt))
        XCTAssertEqual(item.state, .pending)
        XCTAssertEqual(item.options.map(\.displayAction), ["A「星河」", "B「极光」"])
        XCTAssertEqual(item.options.map(\.replyText), ["A「星河」", "B「极光」"])
        XCTAssertEqual(item.options.map { $0.supportingText(fallback: "备用") }, ["", ""], "Nothing is added to the agent's words")
        for option in item.options {
            XCTAssertFalse(option.isRecommended)
            XCTAssertEqual(try BackgroundReply(card: item, option: option).nativeID, sid)
        }
        let listed = try XCTUnwrap(choices("选哪个？\n- **A.** 春天\n- B、夏天\n- C：秋天"))
        XCTAssertEqual(listed.options.map(\.label), ["A. 春天", "B、夏天", "C：秋天"])
        XCTAssertEqual(listed.options.map(\.replyText), ["A. 春天", "B、夏天", "C：秋天"])
        let asked = TriageEngine.LiveSessionEvent(gateID: "ask", agent: .claude, eventKind: "question",
            sessionID: "claude-" + sid, cwd: "/tmp", projectName: "sample", userPrompt: nil, lastAssistantMessage: nil,
            questionJSON: #"{"questions":[{"question":"用哪个？","options":[{"label":"SQLite (Recommended)","description":"无需迁移"},{"label":"JSON"}]}]}"#,
            errorMessage: nil, transcriptPath: nil, terminationReason: nil, createdAt: Date(), sourceExcerpt: "", holdsBlockingGate: false)
        let native = try XCTUnwrap(triage.fallbackHeuristicDecision(for: asked, workstreamID: nil, level: .advisor).card).options.filter { $0.kind == .reply }
        XCTAssertEqual(native.map(\.label), ["SQLite (Recommended)", "JSON"])
        XCTAssertEqual(native.map(\.replyText), ["SQLite (Recommended)", "JSON"])
        XCTAssertEqual(native[0].supportingText(fallback: ""), "无需迁移")
        XCTAssertNil(choices(prompt, kind: "question"))
        XCTAssertNil(choices(prompt, kind: "error"))
        XCTAssertNil(choices("A「甲」还是 C「丙」？"))
        XCTAssertNil(choices("A「甲」B「乙」C「丙」D「丁」选哪个？"))
        XCTAssertNil(choices("已比较 A「甲」和 B「乙」。"))
        XCTAssertNil(choices("要继续吗？"))
    }

    private func card() -> MasterDecisionCard {
        MasterDecisionCard(id: "card", createdAt: Date(), updatedAt: Date(), sessionID: "codex-" + sid,
                           agent: .codex, projectName: "demo", eventKind: "stop", headline: "选项",
                           state: .pending, options: [option], hostApp: "T3 Code (Beta)", cwd: "/tmp")
    }

    func testNoSessionGuessOrCrossTargetOverride() throws {
        let ok = try BackgroundReply(card: card(), option: option)
        XCTAssertTrue(ok.viaT3)
        XCTAssertEqual(ok.nativeID, sid)
        XCTAssertEqual(ok.hostID, "codex-" + sid)
        for raw in [nil, "codex-proc-123", "claude-" + sid, "prefix-" + sid, sid + "-suffix"] {
            var item = card(); item.sessionID = raw
            XCTAssertThrowsError(try BackgroundReply(card: item))
        }
        var other = option
        other.targetSessionID = "codex-" + UUID().uuidString
        var item = card(); item.options = [other]
        XCTAssertThrowsError(try BackgroundReply(card: item, option: other))
        XCTAssertThrowsError(try BackgroundReply(card: item, option: option))
        other.targetSessionID = nil; other.targetCWD = "/"
        item.options = [other]
        XCTAssertThrowsError(try BackgroundReply(card: item, option: other))
    }

    func testOpenClaudeClientIsSentThroughItsWindow() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func register(_ pid: Int32) throws {
            let info: [String: Any] = ["pid": pid, "sessionId": sid, "kind": "interactive", "status": "idle"]
            try JSONSerialization.data(withJSONObject: info).write(to: root.appendingPathComponent("\(pid).json"))
        }
        var claude = card()
        claude.agent = .claude; claude.sessionID = "claude-" + sid; claude.hostApp = "Claude"
        let target = try BackgroundReply(card: claude, option: option)
        XCTAssertFalse(target.heldByOpenClaude(sessions: root))
        try register(getpid())
        // An idle but open client still owns the in-memory conversation.
        XCTAssertTrue(target.heldByOpenClaude(sessions: root))
        XCTAssertTrue(target.needsOriginalWindow(sessions: root))
        claude.hostApp = "T3 Code"
        XCTAssertFalse(try BackgroundReply(card: claude, option: option).heldByOpenClaude(sessions: root))
        XCTAssertFalse(try BackgroundReply(card: claude, option: option).needsOriginalWindow(sessions: root))
        var codex = card(); codex.hostApp = nil
        XCTAssertFalse(try BackgroundReply(card: codex, option: option).heldByOpenClaude(sessions: root))
        XCTAssertFalse(try BackgroundReply(card: codex, option: option).needsOriginalWindow(sessions: root))
    }

    func testAntigravityCardRoutesThroughOriginalWindowAndPreservesSafetyGuards() throws {
        var agy = card()
        agy.agent = .agy
        agy.sessionID = "agy-" + sid
        agy.hostApp = "Antigravity"

        let target = try BackgroundReply(card: agy, option: option)
        XCTAssertEqual(target.agent, .agy)
        XCTAssertEqual(target.nativeID, sid)
        XCTAssertEqual(target.hostID, "agy-" + sid)
        XCTAssertFalse(target.heldByOpenClaude())
        XCTAssertTrue(target.needsOriginalWindow())

        agy.eventKind = "error"
        XCTAssertTrue(try BackgroundReply(card: agy, option: option).needsOriginalWindow())

        for blockedEvent in ["question", "approval", "PreToolUse", "dispatch_done"] {
            var bad = agy; bad.eventKind = blockedEvent
            XCTAssertThrowsError(try BackgroundReply(card: bad, option: option))
        }
        for badID in [nil, "agy-proc-123", "claude-" + sid, "codex-" + sid] {
            var bad = agy; bad.eventKind = "stop"; bad.sessionID = badID
            XCTAssertThrowsError(try BackgroundReply(card: bad, option: option))
        }
        var crossAgent = option
        crossAgent.targetAgent = .claude
        var mismatch = agy; mismatch.eventKind = "stop"; mismatch.options = [crossAgent]
        XCTAssertThrowsError(try BackgroundReply(card: mismatch, option: crossAgent))
    }

    func testNeverAnswersHostRequestsOrReopensOldOptions() {
        for event in ["question", "approval", "PreToolUse", "dispatch_done"] {
            var item = card(); item.eventKind = event
            XCTAssertThrowsError(try BackgroundReply(card: item))
        }
        for state in [MasterCardState.expired, .resolved, .autoHandled] {
            var item = card(); item.state = state
            XCTAssertThrowsError(try BackgroundReply(card: item))
        }
    }

    func testT3UsesOnlyUniqueActiveStrongMappingAndCorrectWorktree() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dir = root.appendingPathComponent("userdata")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dir.appendingPathComponent("statev2.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        func sql(_ s: String) { XCTAssertEqual(sqlite3_exec(db, s, nil, nil, nil), SQLITE_OK) }
        sql("""
        CREATE TABLE projection_projects(project_id, workspace_root, deleted_at, archived_at);
        CREATE TABLE orchestration_v2_projection_threads(thread_id, project_id, active_provider_thread_id, payload_json, deleted_at, archived_at);
        CREATE TABLE orchestration_v2_projection_provider_threads(provider_thread_id, thread_id, driver, payload_json);
        CREATE TABLE orchestration_v2_projection_messages(thread_id, role, created_at);
        INSERT INTO orchestration_v2_projection_messages VALUES ('mcp:test','user','2026-01-01T00:00:00.001Z');
        INSERT INTO orchestration_v2_projection_messages VALUES ('mcp:test','assistant','2026-01-01T00:00:30.001Z');
        INSERT INTO projection_projects VALUES ('p','/another',NULL,NULL);
        INSERT INTO orchestration_v2_projection_threads VALUES ('mcp:test','p','current','{"worktreePath":"/tmp"}',NULL,NULL);
        INSERT INTO orchestration_v2_projection_provider_threads VALUES ('current','mcp:test','codex','{"nativeThreadRef":{"nativeId":"\(sid)","strength":"strong"}}');
        """)
        let resolver = T3Delivery(root: root)
        let target = try BackgroundReply(card: card())
        XCTAssertEqual(try resolver.thread(for: target), "mcp:test")
        let origin = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-01T00:00:01Z"))
        try resolver.checkLatestInput(thread: "mcp:test", origin: origin)
        sql("INSERT INTO orchestration_v2_projection_messages VALUES ('mcp:test','user','2026-01-01T00:00:02.001Z')")
        XCTAssertThrowsError(try resolver.checkLatestInput(thread: "mcp:test", origin: origin))
        XCTAssertThrowsError(try resolver.checkLatestInput(thread: "missing", origin: origin))
        var otherCard = card()
        otherCard.sessionID = "codex-" + UUID().uuidString
        XCTAssertNil(try resolver.binding(for: BackgroundReply(card: otherCard)))
        for update in ["UPDATE orchestration_v2_projection_threads SET archived_at='now'",
                       "UPDATE orchestration_v2_projection_threads SET active_provider_thread_id='old'",
                       "UPDATE orchestration_v2_projection_threads SET payload_json='{}'",
                       "UPDATE orchestration_v2_projection_provider_threads SET driver='claudeAgent'",
                       "UPDATE orchestration_v2_projection_provider_threads SET payload_json=replace(payload_json, 'strong','weak')",
                       "INSERT INTO orchestration_v2_projection_provider_threads SELECT * FROM orchestration_v2_projection_provider_threads"] {
            sql("BEGIN; " + update + "; COMMIT;")
            XCTAssertThrowsError(try resolver.thread(for: target))
            sql("DELETE FROM orchestration_v2_projection_provider_threads WHERE rowid>1; UPDATE orchestration_v2_projection_threads SET archived_at=NULL,active_provider_thread_id='current',payload_json='{\"worktreePath\":\"/tmp\"}'; UPDATE orchestration_v2_projection_provider_threads SET driver='codex',payload_json=replace(payload_json,'weak','strong')")
            XCTAssertEqual(try resolver.thread(for: target), "mcp:test")
        }
    }
}
