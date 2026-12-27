import Foundation
import SQLite3

/// Persistent SQLite ledger + live Markdown mirrors (`BOARD.md` & `policy.md`) in `~/.agent-pulse/`.
final class MasterDatabase: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.agentpulse.masterdb", qos: .utility)
    private var db: OpaquePointer?

    let baseDir: URL
    let dbURL: URL
    let boardURL: URL
    let policyURL: URL
    let memoryURL: URL
    let masterWorkspaceURL: URL
    let chatWorkspaceURL: URL

    private let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(baseDir: URL? = nil) {
        let root = baseDir ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".agent-pulse", isDirectory: true)
        self.baseDir = root
        self.dbURL = root.appendingPathComponent("master.db")
        self.boardURL = root.appendingPathComponent("BOARD.md")
        self.policyURL = root.appendingPathComponent("policy.md")
        self.memoryURL = root.appendingPathComponent("MEMORY.md")
        self.masterWorkspaceURL = root.appendingPathComponent("master-workspace", isDirectory: true)
        self.chatWorkspaceURL = root.appendingPathComponent("chat-workspace", isDirectory: true)

        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: masterWorkspaceURL, withIntermediateDirectories: true)
        ensureDefaultPolicyFile()
        ensureDefaultMemoryFile()
        openAndMigrate()
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    // MARK: - Setup

    private func openAndMigrate() {
        queue.sync {
            let openCode = sqlite3_open(dbURL.path, &db)
            if openCode != SQLITE_OK {
                let errMsg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "code=\(openCode)"
                AppLogger.shared.error("sqlite3_open failed for \(dbURL.path): \(errMsg)", category: "db")
                return
            }
            executeUnlocked("PRAGMA journal_mode=WAL;")
            executeUnlocked("PRAGMA synchronous=NORMAL;")

            executeUnlocked("""
                CREATE TABLE IF NOT EXISTS workstreams (
                    id TEXT PRIMARY KEY,
                    project_key TEXT NOT NULL,
                    payload_json TEXT NOT NULL,
                    updated_at REAL NOT NULL,
                    is_archived INTEGER NOT NULL DEFAULT 0
                );
            """)

            executeUnlocked("""
                CREATE TABLE IF NOT EXISTS transcript_offsets (
                    session_id TEXT PRIMARY KEY,
                    transcript_path TEXT NOT NULL,
                    byte_offset INTEGER NOT NULL DEFAULT 0,
                    updated_at REAL NOT NULL
                );
            """)

            executeUnlocked("""
                CREATE TABLE IF NOT EXISTS activity_log (
                    id TEXT PRIMARY KEY,
                    workstream_id TEXT,
                    kind TEXT NOT NULL,
                    message TEXT NOT NULL,
                    created_at REAL NOT NULL
                );
            """)

            executeUnlocked("""
                CREATE TABLE IF NOT EXISTS decisions (
                    id TEXT PRIMARY KEY,
                    payload_json TEXT NOT NULL,
                    created_at REAL NOT NULL
                );
            """)

            executeUnlocked("""
                CREATE TABLE IF NOT EXISTS chat_messages (
                    id TEXT PRIMARY KEY,
                    payload_json TEXT NOT NULL,
                    created_at REAL NOT NULL
                );
            """)

            // Where each CLI keeps the conversation with Pulse.
            executeUnlocked("""
                CREATE TABLE IF NOT EXISTS pulse_sessions (
                    backend TEXT PRIMARY KEY,
                    session_id TEXT NOT NULL
                );
            """)

            executeUnlocked("""
                CREATE TABLE IF NOT EXISTS tracked_sessions (
                    id TEXT PRIMARY KEY,
                    payload_json TEXT NOT NULL,
                    updated_at REAL NOT NULL
                );
            """)

            executeUnlocked("""
                CREATE TABLE IF NOT EXISTS master_feed (
                    id TEXT PRIMARY KEY,
                    payload_json TEXT NOT NULL,
                    created_at REAL NOT NULL
                );
            """)
        }
    }

    private func ensureDefaultPolicyFile() {
        guard !FileManager.default.fileExists(atPath: policyURL.path) else { return }
        let defaultPolicy = """
        # AgentPulse Master Policy (`~/.agent-pulse/policy.md`)

        这份文件定义了 Master Agent 在整理进度与后续自动代理时的判断偏好，你可以随时直接编辑。

        ## 1. 值得弹出灵动岛打扰我的情况（Escalate）
        - 需要架构/产品/交互取舍，或需求存在歧义
        - 涉及高风险或对外副作用：`git push`、删除文件/数据、修改全局配置、发消息/PR/部署
        - 同一个 Git 仓库与分支下，有 2 个及以上 Agent 同时修改（并行冲突风险）
        - Agent 连续报错或卡住等待人工确认

        ## 2. 低打扰汇总（Digest Only）
        - 常规单测/构建/只读代码调研完成
        - 局部重构或文档整理正常推进中

        ## 3. 自主代理区（Autopilot）
        - 自动允许只读命令、当前项目内测试与类型检查
        - 若 Agent 改完代码未运行验证就停下询问「要不要跑测试」，自动回复让其运行测试并修完报错再汇报

        ## 4. 用户纠正规则（自动生效）
        <!-- Master 会将你在面板中点击「以后放行 / 以后问我 / 以后拦截」的规则追加在这里，格式：- [ALLOW|ASK|DENY] 关键字 -->
        """
        try? defaultPolicy.write(to: policyURL, atomically: true, encoding: .utf8)
    }

    func readPolicyText() -> String {
        (try? String(contentsOf: policyURL, encoding: .utf8)) ?? ""
    }

    private func ensureDefaultMemoryFile() {
        guard !FileManager.default.fileExists(atPath: memoryURL.path) else { return }
        let defaultMemory = """
        # AgentPulse Master Memory (`~/.agent-pulse/MEMORY.md`)

        这里记录跨会话、跨项目沉淀下来的长期上下文与用户习惯（如各仓库背景、技术栈偏好、重要决策结论）。
        Master 可以通过 `save_memory` 工具追加高价值记忆，你也可以随时手动编辑或清理。

        ## 长期记忆
        """
        try? defaultMemory.write(to: memoryURL, atomically: true, encoding: .utf8)
    }

    func readMemoryText() -> String {
        (try? String(contentsOf: memoryURL, encoding: .utf8)) ?? ""
    }

    func appendMemoryNote(_ note: String) {
        let clean = note
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }

        queue.sync {
            ensureDefaultMemoryFile()
            var content = (try? String(contentsOf: memoryURL, encoding: .utf8)) ?? ""
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            let stamp = formatter.string(from: Date())
            let line = "- [\(stamp)] \(clean)"
            if content.contains(clean) { return }
            if !content.hasSuffix("\n") { content += "\n" }
            content += "\(line)\n"
            try? content.write(to: memoryURL, atomically: true, encoding: .utf8)
        }
    }

    /// Pulse talks to the user and judges sessions in two separate conversations. Each has its own folder, with its role
    /// (`AGENTS.md`, `CLAUDE.md`, `GEMINI.md`) and an Antigravity plugin (0600) that carries its launch token.
    func prepareMasterWorkspace(mcpScriptPath: String, socketPath: String, controlToken: String, chatToken: String) {
        prepare(masterWorkspaceURL, role: MasterPrompts.eventRole, channel: .events, mcpScriptPath, socketPath, controlToken)
        prepare(chatWorkspaceURL, role: MasterPrompts.chatRole, channel: .chat, mcpScriptPath, socketPath, chatToken)
    }

    private func plugin(in workspace: URL) -> URL { workspace.appendingPathComponent(".agents/plugins/agent-pulse-master", isDirectory: true) }

    private func prepare(_ workspace: URL, role: String, channel: LocalCLIBrain.Channel, _ script: String, _ socket: String, _ token: String) {
        let fm = FileManager.default, plugin = plugin(in: workspace)
        try? fm.createDirectory(at: plugin, withIntermediateDirectories: true)
        for filename in ["AGENTS.md", "CLAUDE.md", "GEMINI.md"] {
            try? role.write(to: workspace.appendingPathComponent(filename), atomically: true, encoding: .utf8)
        }
        let server: [String: Any] = ["command": "/usr/bin/python3", "args": [script],
                                     "env": LocalCLIBrain.toolEnvironment(channel: channel, socket: socket, token: token)]
        let mcpConfigURL = plugin.appendingPathComponent("mcp_config.json")
        for (url, content) in [(plugin.appendingPathComponent("plugin.json"), ["name": "agent-pulse-master"]),
                               (mcpConfigURL, ["mcpServers": ["agent_pulse": server]])] as [(URL, [String: Any])] {
            try? JSONSerialization.data(withJSONObject: content, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: mcpConfigURL.path)
    }

    /// Removes ephemeral token config on shutdown so stale secrets never linger on disk.
    func cleanupMasterWorkspaceSecrets() {
        for workspace in [masterWorkspaceURL, chatWorkspaceURL] {
            try? FileManager.default.removeItem(at: plugin(in: workspace).appendingPathComponent("mcp_config.json"))
        }
    }

    /// Waits until everything is written. Called before the app quits.
    func finishWriting() { queue.sync {} }

    func appendUserRule(directive: String, pattern: String) {
        let cleanPattern = pattern
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPattern.isEmpty else { return }

        queue.sync {
            var content = (try? String(contentsOf: policyURL, encoding: .utf8)) ?? ""
            let sectionHeader = "## 4. 用户纠正规则（自动生效）"
            let ruleLine = "- [\(directive.uppercased())] \(cleanPattern)"

            if content.contains(ruleLine) {
                return
            }

            if !content.contains(sectionHeader) {
                if !content.hasSuffix("\n") { content += "\n" }
                content += "\n\(sectionHeader)\n"
            }
            if !content.hasSuffix("\n") { content += "\n" }
            content += "\(ruleLine)\n"
            try? content.write(to: policyURL, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - Master Decision & Timeline Feed (SQLite Persistence)

    /// A record that cannot be read must not hide the others.
    private static let isWaiting = "(CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.state') END) IS 'pending'"

    /// The newest cards, and every one that still waits for the user, however old.
    func loadFeedItems(limit: Int = 120) -> [MasterDecisionCard] {
        queue.sync {
            guard let db else { return [] }
            let sql = """
                SELECT payload_json FROM master_feed
                WHERE id IN (SELECT id FROM master_feed ORDER BY created_at DESC LIMIT ?) OR \(Self.isWaiting)
                ORDER BY created_at ASC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_int(stmt, 1, Int32(limit))
            let decoder = JSONDecoder()
            var items: [MasterDecisionCard] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let cStr = sqlite3_column_text(stmt, 0) else { continue }
                let json = String(cString: cStr)
                if let data = json.data(using: .utf8),
                   let card = try? decoder.decode(MasterDecisionCard.self, from: data) {
                    items.append(card)
                }
            }
            return items
        }
    }

    func saveFeedItem(_ card: MasterDecisionCard) {
        queue.async { [weak self] in
            guard let self, let db = self.db else { return }
            let encoder = JSONEncoder()
            guard let data = try? encoder.encode(card),
                  let json = String(data: data, encoding: .utf8) else { return }

            let sql = """
                INSERT INTO master_feed (id, payload_json, created_at)
                VALUES (?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    payload_json = excluded.payload_json,
                    created_at = excluded.created_at;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, card.id, -1, self.transientDestructor)
            sqlite3_bind_text(stmt, 2, json, -1, self.transientDestructor)
            sqlite3_bind_double(stmt, 3, card.createdAt.timeIntervalSince1970)
            sqlite3_step(stmt)

            self.executeUnlocked("""
                DELETE FROM master_feed WHERE id NOT IN (
                    SELECT id FROM master_feed ORDER BY created_at DESC LIMIT 200
                ) AND NOT \(Self.isWaiting);
            """)
        }
    }

    func clearFeedItems() {
        queue.async { [weak self] in
            self?.executeUnlocked("DELETE FROM master_feed;")
        }
    }

    // MARK: - The conversation with Pulse

    /// Runs one statement. Values are text or numbers. The rows come back as text.
    @discardableResult
    private func rows(_ sql: String, _ values: [Any] = []) -> [[String]] {
        var stmt: OpaquePointer?
        guard let db, sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        for (index, value) in values.enumerated() {
            if let number = value as? Double { sqlite3_bind_double(stmt, Int32(index + 1), number) }
            else { sqlite3_bind_text(stmt, Int32(index + 1), "\(value)", -1, transientDestructor) }
        }
        var found: [[String]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            found.append((0..<sqlite3_column_count(stmt)).map { sqlite3_column_text(stmt, $0).map { String(cString: $0) } ?? "" })
        }
        return found
    }

    /// The newest messages, oldest first. Older ones stay in the database.
    func loadChatMessages(limit: Int = 2_000) -> [PulseMessage] {
        queue.sync { rows("SELECT payload_json FROM chat_messages ORDER BY created_at DESC LIMIT \(limit);") }
            .compactMap { $0.first.flatMap { try? JSONDecoder().decode(PulseMessage.self, from: Data($0.utf8)) } }.reversed()
    }
    func saveChatMessages(_ messages: [PulseMessage]) {
        let saved = messages.compactMap { message in (try? JSONEncoder().encode(message)).map { (message, String(decoding: $0, as: UTF8.self)) } }
        guard !saved.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.executeUnlocked("BEGIN;")
            for (message, json) in saved {
                self.rows("INSERT INTO chat_messages (id, payload_json, created_at) VALUES (?, ?, ?) ON CONFLICT(id) DO UPDATE SET payload_json = excluded.payload_json;",
                          [message.id, json, message.createdAt.timeIntervalSince1970])
            }
            self.executeUnlocked("COMMIT;")
        }
    }
    func deleteChatMessage(_ id: String) {
        queue.async { [weak self] in self?.rows("DELETE FROM chat_messages WHERE id = ?;", [id]) }
    }

    func chatSession(for backend: MasterBrainBackend) -> String? {
        queue.sync { rows("SELECT session_id FROM pulse_sessions WHERE backend = ?;", [backend.rawValue]) }.first?.first
    }
    func saveChatSession(_ session: String, for backend: MasterBrainBackend) {
        queue.async { [weak self] in
            self?.rows("INSERT INTO pulse_sessions (backend, session_id) VALUES (?, ?) ON CONFLICT(backend) DO UPDATE SET session_id = excluded.session_id;", [backend.rawValue, session])
        }
    }
    /// Only that one. The user may have started the conversation again in the meantime.
    func forgetChatSession(_ session: String, for backend: MasterBrainBackend) {
        queue.async { [weak self] in self?.rows("DELETE FROM pulse_sessions WHERE backend = ? AND session_id = ?;", [backend.rawValue, session]) }
    }

    // MARK: - Tracked sessions

    func loadTrackedSessions() -> [TrackedSession] {
        queue.sync { rows("SELECT payload_json FROM tracked_sessions;") }
            .compactMap { $0.first.flatMap { try? JSONDecoder().decode(TrackedSession.self, from: Data($0.utf8)) } }
    }

    /// Keeps the 1,000 sessions that reported last, which is several months of work.
    func saveTrackedSession(_ row: TrackedSession) {
        guard let data = try? JSONEncoder().encode(row) else { return }
        queue.async { [weak self] in
            self?.rows("INSERT INTO tracked_sessions (id, payload_json, updated_at) VALUES (?, ?, ?) ON CONFLICT(id) DO UPDATE SET payload_json = excluded.payload_json, updated_at = excluded.updated_at;",
                       [row.id, String(decoding: data, as: UTF8.self), row.updatedAt.timeIntervalSince1970])
            self?.rows("DELETE FROM tracked_sessions WHERE id NOT IN (SELECT id FROM tracked_sessions ORDER BY updated_at DESC LIMIT 1000);")
        }
    }

    // MARK: - Workstreams

    func loadWorkstreams(includeArchived: Bool = false) -> [Workstream] {
        queue.sync {
            guard let db else { return [] }
            let sql = includeArchived
                ? "SELECT payload_json FROM workstreams ORDER BY updated_at DESC;"
                : "SELECT payload_json FROM workstreams WHERE is_archived = 0 ORDER BY updated_at DESC;"

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }

            let decoder = JSONDecoder()
            var results: [Workstream] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let cStr = sqlite3_column_text(stmt, 0) else { continue }
                let str = String(cString: cStr)
                if let data = str.data(using: .utf8),
                   let ws = try? decoder.decode(Workstream.self, from: data) {
                    results.append(ws)
                }
            }
            return results
        }
    }

    func saveWorkstreams(_ workstreams: [Workstream]) {
        queue.async { [weak self] in
            guard let self, let db = self.db else { return }
            let encoder = JSONEncoder()
            let sql = """
                INSERT INTO workstreams (id, project_key, payload_json, updated_at, is_archived)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    project_key = excluded.project_key,
                    payload_json = excluded.payload_json,
                    updated_at = excluded.updated_at,
                    is_archived = excluded.is_archived;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }

            self.executeUnlocked("BEGIN IMMEDIATE;")
            for ws in workstreams {
                guard let data = try? encoder.encode(ws),
                      let json = String(data: data, encoding: .utf8) else { continue }
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, ws.id, -1, self.transientDestructor)
                sqlite3_bind_text(stmt, 2, ws.projectKey, -1, self.transientDestructor)
                sqlite3_bind_text(stmt, 3, json, -1, self.transientDestructor)
                sqlite3_bind_double(stmt, 4, ws.updatedAt.timeIntervalSince1970)
                sqlite3_bind_int(stmt, 5, ws.isArchived ? 1 : 0)
                sqlite3_step(stmt)
            }
            self.executeUnlocked("COMMIT;")
        }
    }

    // MARK: - Transcript Byte Offsets

    func loadTranscriptOffset(sessionID: String) -> (path: String, offset: UInt64)? {
        queue.sync {
            guard let db else { return nil }
            let sql = "SELECT transcript_path, byte_offset FROM transcript_offsets WHERE session_id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, sessionID, -1, transientDestructor)
            if sqlite3_step(stmt) == SQLITE_ROW, let cPath = sqlite3_column_text(stmt, 0) {
                let path = String(cString: cPath)
                let offset = UInt64(max(0, sqlite3_column_int64(stmt, 1)))
                return (path, offset)
            }
            return nil
        }
    }

    func saveTranscriptOffset(sessionID: String, path: String, offset: UInt64) {
        queue.async { [weak self] in
            guard let self, let db = self.db else { return }
            let sql = """
                INSERT INTO transcript_offsets (session_id, transcript_path, byte_offset, updated_at)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(session_id) DO UPDATE SET
                    transcript_path = excluded.transcript_path,
                    byte_offset = excluded.byte_offset,
                    updated_at = excluded.updated_at;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, sessionID, -1, self.transientDestructor)
            sqlite3_bind_text(stmt, 2, path, -1, self.transientDestructor)
            sqlite3_bind_int64(stmt, 3, Int64(offset))
            sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
            sqlite3_step(stmt)
        }
    }

    // MARK: - Activity Log

    func loadRecentActivity(limit: Int = 60) -> [MasterActivityEntry] {
        queue.sync {
            guard let db else { return [] }
            let sql = "SELECT id, workstream_id, kind, message, created_at FROM activity_log ORDER BY created_at DESC LIMIT ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_int(stmt, 1, Int32(limit))
            var entries: [MasterActivityEntry] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idPtr = sqlite3_column_text(stmt, 0),
                      let kindPtr = sqlite3_column_text(stmt, 2),
                      let msgPtr = sqlite3_column_text(stmt, 3) else { continue }
                let wsID = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
                let created = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
                entries.append(MasterActivityEntry(
                    id: String(cString: idPtr),
                    workstreamID: wsID,
                    kind: String(cString: kindPtr),
                    message: String(cString: msgPtr),
                    createdAt: created
                ))
            }
            return entries
        }
    }

    func appendActivity(_ entry: MasterActivityEntry) {
        queue.async { [weak self] in
            guard let self, let db = self.db else { return }
            let sql = "INSERT OR REPLACE INTO activity_log (id, workstream_id, kind, message, created_at) VALUES (?, ?, ?, ?, ?);"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, entry.id, -1, self.transientDestructor)
            if let wsID = entry.workstreamID {
                sqlite3_bind_text(stmt, 2, wsID, -1, self.transientDestructor)
            } else {
                sqlite3_bind_null(stmt, 2)
            }
            sqlite3_bind_text(stmt, 3, entry.kind, -1, self.transientDestructor)
            sqlite3_bind_text(stmt, 4, entry.message, -1, self.transientDestructor)
            sqlite3_bind_double(stmt, 5, entry.createdAt.timeIntervalSince1970)
            sqlite3_step(stmt)

            // Keep table bounded to last 300 entries
            self.executeUnlocked("""
                DELETE FROM activity_log WHERE id NOT IN (
                    SELECT id FROM activity_log ORDER BY created_at DESC LIMIT 300
                );
            """)
        }
    }

    // MARK: - Live BOARD.md Mirror

    func writeBoardMarkdown(workstreams: [Workstream]) {
        queue.async { [weak self] in
            guard let self else { return }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withFullDate, .withTime, .withSpaceBetweenDateAndTime]

            let visible = workstreams.filter { !$0.isArchived }
            let grouped = Dictionary(grouping: visible, by: \.projectName)
            let sortedProjects = grouped.keys.sorted()

            var md = "# AgentPulse Master Board\n\n"
            md += "_Last synced: \(formatter.string(from: Date())) · Workstreams: \(visible.count)_\n\n"

            if visible.isEmpty {
                md += "当前暂无活跃工作流。\n"
            } else {
                let needsYou = visible.filter { $0.status == .needsYou }
                if !needsYou.isEmpty {
                    md += "## 需你拍板 (\(needsYou.count))\n\n"
                    for ws in needsYou {
                        md += "- **[\(ws.projectName)] \(ws.title)** — \(ws.attentionReason ?? ws.summary)"
                        if let rec = ws.recommendation, !rec.isEmpty {
                            md += "  \n  - Master 建议: \(rec)"
                        }
                        md += "\n"
                    }
                    md += "\n"
                }

                md += "## 项目进度总览\n\n"
                for project in sortedProjects {
                    md += "### \(project)\n\n"
                    for ws in (grouped[project] ?? []) {
                        let agentsStr = ws.agents.map(\.displayName).joined(separator: ", ")
                        let gitStr = ws.gitSnapshot.map { " · `\($0.shortBadge)`" } ?? ""
                        md += "- **[\(ws.status.label)] \(ws.title)** (\(agentsStr)\(gitStr))\n"
                        md += "  - 进展: \(ws.summary)\n"
                        if let next = ws.nextAction, !next.isEmpty {
                            md += "  - 下一步: \(next)\n"
                        }
                        if let conflict = ws.conflictWarning {
                            md += "  - ⚠️ 并发冲突: \(conflict)\n"
                        }
                    }
                    md += "\n"
                }
            }

            try? md.write(to: self.boardURL, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - Helper

    private func executeUnlocked(_ sql: String) {
        guard let db else { return }
        sqlite3_exec(db, sql, nil, nil, nil)
    }
}
