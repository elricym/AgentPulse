import Foundation
import SQLite3

/// The identity must come from the pending request. Never substitute another session in the project.
struct BackgroundReply: Sendable {
    let agent: AgentKind
    let nativeID: String
    /// Where the agent was when the card was made. The session itself may belong to another folder.
    var cwd: String
    let origin: Date
    let path: String?
    /// The app the session was last seen in. Nil when AgentPulse does not know.
    let host: String?
    var viaT3: Bool
    var hostID: String { "\(agent.rawValue)-\(nativeID)" }

    init(card: MasterDecisionCard, option: MasterActionOption? = nil) throws {
        guard card.state == .pending, ["stop", "error"].contains(card.eventKind),
              let agent = card.agent, agent == .codex || agent == .claude || agent == .agy,
              let sid = card.sessionID, let cwd = card.cwd, cwd.hasPrefix("/"),
              option.map({ $0.kind == .reply && card.options.contains($0) }) ?? true,
              option?.targetAgent == nil || option?.targetAgent == agent,
              option?.targetSessionID == nil || option?.targetSessionID == sid,
              option?.targetCWD == nil || option?.targetCWD.map(nativePath) == nativePath(cwd) else {
            throw NativeRunner.Failure.failed(T("未发送。请在原客户端核对会话或处理原生提问。", "Not sent. Check the session or answer it in its own app."))
        }
        let prefix = agent.rawValue + "-"
        let raw = sid.hasPrefix(prefix) ? String(sid.dropFirst(prefix.count)) : sid
        guard let uuid = UUID(uuidString: raw) else { throw NativeRunner.Failure.failed(T("缺少原生会话 ID，未发送。", "The session ID is missing, so nothing was sent.")) }
        self.nativeID = uuid.uuidString.lowercased()
        self.agent = agent
        self.cwd = nativePath(cwd)
        // An answer fits only the question it was written for. What Pulse wrote is confirmed by the user right now.
        self.origin = card.isPulseDraft == true ? Date() : card.eventCreatedAt ?? card.createdAt
        self.path = card.transcriptPath
        self.host = card.hostApp.flatMap { $0.isEmpty ? nil : $0 }
        self.viaT3 = ["t3 code", "t3 code (beta)", "com.t3tools.t3code"].contains(card.hostApp?.lowercased() ?? "")
    }

    /// An open Claude client keeps the session in memory. Resuming it behind that client's back would
    /// fork the transcript, so such replies must go through the original window instead.
    func heldByOpenClaude(sessions root: URL = NativeRunner.claudeSessionsRoot) -> Bool {
        agent == .claude && !viaT3 && NativeRunner.hasClaudeWriter(nativeID, root: root, besidesT3: true)
    }

    /// Antigravity keeps every conversation inside its desktop app and offers no background reply
    /// channel. Route it through the original window, like an open Claude client.
    func needsOriginalWindow(sessions root: URL = NativeRunner.claudeSessionsRoot) -> Bool {
        agent == .agy || heldByOpenClaude(sessions: root)
    }

    /// An agent at work keeps writing its record. T3 has a queue for that, and knows if the user wrote something new.
    func growing(_ session: NativeSession) -> Bool { viaT3 && session.state == NativeSession.working }

    func resolve(in history: NativeHistory, sharing: Set<String>, aliases: [String: String]) async throws -> NativeSession {
        let rows = await history.scan(selected: aliases[hostID] ?? hostID, sharing: sharing, aliases: aliases)
        var found = rows.first { $0.hostID == hostID }
        // T3 keeps the folder of a thread itself and checks it before sending, wherever the agent went since.
        if viaT3, let row = found, row.messages.isEmpty { found = await history.readAnywhere(row) }
        guard let session = found, viaT3 || session.cwd == cwd, let file = session.file,
              path.map({ nativePath($0) == nativePath(file.path) }) ?? true,
              let input = session.messages.last(where: { $0.role == "user" }), input.date <= origin,
              await history.validate(session, growing: growing(session)) else {
            throw NativeRunner.Failure.failed(T("会话已变化或无法核实，未发送。", "The session changed or could not be checked, so nothing was sent."))
        }
        // Only T3 has an explicit queue owned by the original client. Its pending
        // questions are checked separately immediately before invoking thread send.
        guard session.canReply || growing(session) else { throw NativeRunner.Failure.busy }
        return session
    }
}

/// T3 owns its running provider. A native resume behind T3's back may leave the T3 UI stale.
/// Its CLI is the only writer. SQLite is used read-only to bind the native ID and confirm delivery.
struct T3Delivery: Sendable {
    let root: URL
    init(root: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3")) {
        self.root = root
    }

    private func lookup(_ sql: String, _ values: [String]) throws -> [String]? {
        var handle: OpaquePointer?
        let dbPath = root.appendingPathComponent("userdata/statev2.sqlite").path
        let unavailable = NativeRunner.Failure.failed(T("无法核对 T3 Code 本地会话。", "The T3 Code session could not be checked."))
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw unavailable }
        sqlite3_busy_timeout(handle, 300)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { throw unavailable }
        defer { sqlite3_finalize(stmt) }
        for (i, value) in values.enumerated() {
            sqlite3_bind_text(stmt, Int32(i + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        let step = sqlite3_step(stmt)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else { throw unavailable }
        let result = (0..<sqlite3_column_count(stmt)).map { sqlite3_column_text(stmt, $0).map { String(cString: $0) } ?? "" }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw unavailable }
        return result
    }

    /// The thread that runs this session and the folder T3 keeps for it. Nil when T3 does not run it.
    func binding(for target: BackgroundReply) throws -> (thread: String, folder: String)? {
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("userdata/statev2.sqlite").path) else {
            return nil
        }
        let sql = """
        SELECT t.thread_id, COALESCE(json_extract(t.payload_json, '$.worktreePath'), p.workspace_root)
        FROM orchestration_v2_projection_threads t JOIN projection_projects p ON t.project_id=p.project_id
        JOIN orchestration_v2_projection_provider_threads b ON t.active_provider_thread_id=b.provider_thread_id AND b.thread_id=t.thread_id
        WHERE t.deleted_at IS NULL AND t.archived_at IS NULL AND p.deleted_at IS NULL AND p.archived_at IS NULL
        AND b.driver=? AND json_extract(b.payload_json,'$.nativeThreadRef.nativeId')=?
        AND json_extract(b.payload_json,'$.nativeThreadRef.strength')='strong'
        """
        guard let pair = try lookup(sql, [target.agent == .codex ? "codex" : "claudeAgent", target.nativeID]) else { return nil }
        return (pair[0], nativePath(pair[1]))
    }

    func thread(for target: BackgroundReply) throws -> String {
        guard let (id, folder) = try binding(for: target) else {
            throw NativeRunner.Failure.failed(T("无法定位原 T3 Code 会话，未发送。", "The T3 Code session was not found, so nothing was sent."))
        }
        guard folder == target.cwd, !id.isEmpty, !id.hasPrefix("-") else {
            throw NativeRunner.Failure.failed(T("无法唯一定位原 T3 Code 会话，未发送。", "More than one T3 Code session matches, so nothing was sent."))
        }
        return id
    }

    // Queued user messages can precede their appearance in the provider transcript.
    func checkLatestInput(thread: String, origin: Date) throws {
        let query = """
        SELECT created_at FROM orchestration_v2_projection_messages
        WHERE thread_id=? AND role='user' ORDER BY created_at DESC LIMIT 1
        """
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let row = try lookup(query, [thread]), let latest = format.date(from: row[0]), latest <= origin else {
            throw NativeRunner.Failure.failed(T("T3 会话已变化或无法核实，未发送。", "The T3 session changed or could not be checked, so nothing was sent."))
        }
    }

    func send(_ text: String, to target: BackgroundReply, expected: NativeFile, growing: Bool) throws -> String {
        let id = try thread(for: target)
        let binary = root.appendingPathComponent("bin/t3").path
        func call(_ arguments: [String], input: String? = nil) throws -> NativeRunner.JSON {
            let child = NativeChild(timeout: 12)
            defer { child.close() }
            try child.start(binary, root, ["thread"] + arguments + ["--base-dir", root.path, "--json"], codex: false)
            if let input { try child.writeBytes(Data(input.utf8), submitting: true) }
            try child.closeInput()
            return try child.read {}
        }
        guard let info = try call(["show", id, "--messages", "1"])["thread"] as? NativeRunner.JSON,
              info["threadId"] as? String == id, info["archived"] as? Bool == false,
              info["pendingRequestCount"] as? Int == 0, let status = info["status"] as? String,
              ["completed", "running"].contains(status),
              try thread(for: target) == id, expected.isCurrent(growing: growing) else { throw NativeRunner.Failure.busy }
        try checkLatestInput(thread: id, origin: target.origin)
        let receipt = try call(["send", id, "-"], input: text)
        let unknown = NativeRunner.Failure.unknown(T("请检查 T3 Code 原会话", "Check the T3 Code session"))
        guard receipt["threadId"] as? String == id, let message = receipt["messageId"] as? String else { throw unknown }
        let query = """
        SELECT json_extract(payload_json,'$.text') FROM orchestration_v2_projection_messages
        WHERE thread_id=? AND message_id=? AND role='user'
        """
        for _ in 0..<20 {
            if let row = try? lookup(query, [id, message]), row.first == text {
                return receipt["delivery"] as? String == "queued" ? "T3 已排队" : "T3 已收到"
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw unknown
    }
}
