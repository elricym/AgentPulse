import Foundation
import SQLite3

/// Read-only local metadata resolver that maps AgentPulse session IDs to native desktop
/// session identifiers and human-readable sidebar titles for Claude Desktop, Codex Desktop,
/// and Antigravity Desktop.
final class SessionMetadataResolver: @unchecked Sendable {
    static let shared = SessionMetadataResolver()

    struct ClaudeDesktopSessionInfo {
        let localSessionID: String
        let cliSessionID: String
        let title: String?
        let cwd: String?
        let isCowork: Bool
        /// Archived in the Claude desktop sidebar.
        let isArchived: Bool
    }

    struct AntigravityConversationInfo {
        let conversationID: String
        let title: String?
        let preview: String?

        var bestTitle: String? {
            if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return title.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let preview, !preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return preview.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return nil
        }
    }

    struct CodexHeadMeta {
        let threadID: String?
        let cwd: String?
    }

    struct CodexThreadInfo {
        let threadID: String
        let name: String?
        let firstUserMessage: String?
        let cwd: String?
        let rolloutPath: String?
        let model: String?
        let isArchived: Bool
        let hasUserEvent: Bool
        let isSubagent: Bool

        var bestTitle: String? {
            if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return name.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let msg = firstUserMessage, !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return msg.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return nil
        }
    }

    private struct CachedClaudeSessionFile {
        let mtime: TimeInterval
        let fileSize: Int
        let info: ClaudeDesktopSessionInfo?
    }

    private struct FileFingerprint: Equatable {
        let path: String
        let mtime: TimeInterval
        let size: UInt64
    }

    private let homeDir: URL
    private let lock = NSLock()
    private var claudeCacheByCLI: [String: ClaudeDesktopSessionInfo] = [:]
    private var claudeFileCache: [String: CachedClaudeSessionFile] = [:]
    private var claudeCacheLoadedAt: Date = .distantPast
    private var agyCacheByID: [String: (info: AntigravityConversationInfo, fetchedAt: Date)] = [:]
    private var codexCacheByID: [String: CodexThreadInfo] = [:]
    private var codexCacheLoadedAt: Date = .distantPast
    private var codexDBFingerprint: [FileFingerprint] = []
    private var codexIndexNames: [String: String] = [:]
    private var codexIndexFingerprint: FileFingerprint? = nil

    private static let uuidRegex = try! NSRegularExpression(
        pattern: #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"#
    )
    private static let localSessionIDRegex = try! NSRegularExpression(
        pattern: #"^local_[A-Za-z0-9_-]{1,80}$"#
    )
    private static let codexHeadIDRegex = try! NSRegularExpression(
        pattern: #""(?:session_id|id)"\s*:\s*"([^"]+)""#
    )
    private static let codexHeadCWDRegex = try! NSRegularExpression(
        pattern: #""cwd"\s*:\s*"((?:\\.|[^"\\])*)""#
    )

    init(homeDir: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.homeDir = homeDir
    }

    // MARK: - ID Extraction Helpers

    func extractUUID(from raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let ns = raw as NSString
        let matches = Self.uuidRegex.matches(in: raw, range: NSRange(location: 0, length: ns.length))
        // Prefer the last UUID (Codex rollout filenames end with the thread UUID)
        guard let last = matches.last else { return nil }
        return ns.substring(with: last.range).lowercased()
    }

    func isLocalClaudeSessionID(_ value: String?) -> Bool {
        guard let value, !value.isEmpty else { return false }
        let ns = value as NSString
        return Self.localSessionIDRegex.firstMatch(in: value, range: NSRange(location: 0, length: ns.length)) != nil
    }

    func extractClaudeSessionUUID(sessionID: String?, transcriptPath: String?) -> String? {
        if let sid = sessionID {
            let stripped = sid.hasPrefix("claude-") ? String(sid.dropFirst("claude-".count)) : sid
            if let uuid = extractUUID(from: stripped) {
                return uuid
            }
        }
        if let path = transcriptPath {
            let base = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            if let uuid = extractUUID(from: base) {
                return uuid
            }
        }
        return nil
    }

    func extractCodexThreadID(sessionID: String?, transcriptPath: String?) -> String? {
        if let sid = sessionID {
            let stripped = sid.hasPrefix("codex-") ? String(sid.dropFirst("codex-".count)) : sid
            if let uuid = extractUUID(from: stripped) {
                return uuid
            }
        }
        if let path = transcriptPath {
            let base = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            if let uuid = extractUUID(from: base) {
                return uuid
            }
            if let head = readCodexHeadMeta(transcriptPath: path), let id = head.threadID {
                return id
            }
        }
        return nil
    }

    func extractAntigravityConversationID(sessionID: String?, transcriptPath: String?) -> String? {
        if let sid = sessionID {
            let stripped = sid.hasPrefix("agy-") ? String(sid.dropFirst("agy-".count)) : sid
            if let uuid = extractUUID(from: stripped) {
                return uuid
            }
        }
        if let path = transcriptPath {
            // ~/.gemini/antigravity/brain/<convId>/.system_generated/logs/transcript.jsonl
            let comps = URL(fileURLWithPath: path).pathComponents
            if let brainIdx = comps.firstIndex(of: "brain"), brainIdx + 1 < comps.count {
                if let uuid = extractUUID(from: comps[brainIdx + 1]) {
                    return uuid
                }
            }
        }
        return nil
    }

    // MARK: - Codex JSONL Head Meta & Thread Metadata Resolution

    func readCodexHeadMeta(transcriptPath: String) -> CodexHeadMeta? {
        let url = URL(fileURLWithPath: transcriptPath)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        // Modern Codex `session_meta` lines embed base_instructions and often span 20-35 KB.
        guard let data = try? handle.read(upToCount: 131_072),
              !data.isEmpty else {
            return nil
        }

        let newlineIdx = data.firstIndex(where: { $0 == 10 || $0 == 13 })
        let firstLineData = newlineIdx.map { data[..<$0] } ?? data[data.startIndex..<data.endIndex]
        if let obj = try? JSONSerialization.jsonObject(with: firstLineData) as? [String: Any] {
            let payload = obj["payload"] as? [String: Any]
            let id = (payload?["id"] as? String)
                ?? (payload?["session_id"] as? String)
                ?? (obj["id"] as? String)
            let cwd = (payload?["cwd"] as? String) ?? (obj["cwd"] as? String)
            return CodexHeadMeta(threadID: extractUUID(from: id) ?? id, cwd: cwd)
        }

        // Fallback if line 0 exceeded 128 KB: `id`/`session_id` and `cwd` sit near the front.
        let prefixText = String(decoding: firstLineData.prefix(4096), as: UTF8.self)
        let ns = prefixText as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        let rawID = Self.codexHeadIDRegex.firstMatch(in: prefixText, range: fullRange)
            .map { ns.substring(with: $0.range(at: 1)) }
        let rawCWD = Self.codexHeadCWDRegex.firstMatch(in: prefixText, range: fullRange)
            .map { ns.substring(with: $0.range(at: 1)) }
            .flatMap { Self.unescapeJSONString($0) }
        guard rawID != nil || rawCWD != nil else { return nil }
        return CodexHeadMeta(threadID: extractUUID(from: rawID) ?? rawID, cwd: rawCWD)
    }

    /// Cleans a raw Codex user prompt (stripping `# Files mentioned by the user: ... ## My request:`
    /// attachment preambles and system XML wrappers) into a concise single-line title/summary.
    static func cleanCodexUserPrompt(_ raw: String?, limit: Int = 120) -> String? {
        guard let raw else { return nil }
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        // Strip Codex Desktop attachment header and jump straight to the actual user request.
        if let range = text.range(of: "## My request:", options: [.caseInsensitive]) {
            let after = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !after.isEmpty {
                text = after
            }
        }

        // Ignore injected XML/system wrapper payloads (e.g. `<environment_context>...`).
        let lower = text.lowercased()
        let ignoredPrefixes = [
            "<environment_context",
            "<app-context",
            "<skills_instructions",
            "<multi_agent_role",
            "<multi_agent_mode",
            "<image_resize_notice",
            "<system-reminder",
            "<turn_aborted",
            "<permissions instructions",
            "<collaboration_mode"
        ]
        if ignoredPrefixes.contains(where: { lower.hasPrefix($0) }) {
            return nil
        }

        var chosenLines: [String] = []
        for rawLine in text.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("<") && line.hasSuffix(">") { continue }
            while line.hasSuffix("\\") {
                line.removeLast()
                line = line.trimmingCharacters(in: .whitespaces)
            }
            if !line.isEmpty {
                chosenLines.append(line)
                if chosenLines.joined(separator: " ").count >= limit {
                    break
                }
            }
        }

        let collapsed = chosenLines
            .joined(separator: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= limit {
            return collapsed
        }
        return String(collapsed.prefix(limit - 1)) + "…"
    }

    /// Non-blocking cache lookup safe to call from `@MainActor` during 1s UI reconciliation.
    func cachedCodexThread(threadID: String) -> CodexThreadInfo? {
        let key = threadID.lowercased()
        lock.lock()
        let hit = codexCacheByID[key]
        lock.unlock()
        return hit
    }

    /// Background cache warmer called from `ProcessScanner.scan()` on a utility queue.
    /// Skips SQLite work when `state_*.sqlite`, its WAL, and `session_index.jsonl` are unchanged.
    func warmCodexCacheIfNeeded(forceRefresh: Bool = false) {
        let codexDir = homeDir.appendingPathComponent(".codex", isDirectory: true)
        let dbURL = latestCodexStateDBURL(in: codexDir)
        let indexURL = codexDir.appendingPathComponent("session_index.jsonl")

        var fingerprints: [FileFingerprint] = []
        if let dbURL {
            if let fp = fileFingerprint(for: dbURL) { fingerprints.append(fp) }
            let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
            if let fp = fileFingerprint(for: walURL) { fingerprints.append(fp) }
        }
        let indexFP = fileFingerprint(for: indexURL)
        if let indexFP { fingerprints.append(indexFP) }

        let now = Date()
        lock.lock()
        let unchanged = !forceRefresh
            && !codexCacheByID.isEmpty
            && fingerprints == codexDBFingerprint
            && now.timeIntervalSince(codexCacheLoadedAt) < 60.0
        lock.unlock()
        guard !unchanged else { return }

        let indexMap = loadCodexSessionIndexIfChanged(url: indexURL, fingerprint: indexFP)
        var freshMap = dbURL.map { loadCodexThreadsFromDB(dbURL: $0, indexNames: indexMap, limit: 400) } ?? [:]

        // Include index-only entries when the SQLite DB is absent or hasn't projected them yet.
        for (id, threadName) in indexMap where freshMap[id] == nil {
            freshMap[id] = CodexThreadInfo(
                threadID: id,
                name: threadName,
                firstUserMessage: nil,
                cwd: nil,
                rolloutPath: nil,
                model: nil,
                isArchived: false,
                hasUserEvent: true,
                isSubagent: false
            )
        }

        lock.lock()
        // Keep any point-resolved older threads that are still referenced, overlaid by fresh data.
        var merged = codexCacheByID
        for (k, v) in freshMap {
            merged[k] = v
        }
        if merged.count > 600 {
            merged = freshMap
        }
        codexCacheByID = merged
        codexDBFingerprint = fingerprints
        codexCacheLoadedAt = Date()
        lock.unlock()
    }

    /// Resolves metadata for a specific Codex thread UUID from `~/.codex/state_*.sqlite`
    /// and `~/.codex/session_index.jsonl`. Safe for background threads (`ProcessScanner`, `TriageEngine`).
    func resolveCodexThread(threadID: String, forceRefresh: Bool = false) -> CodexThreadInfo? {
        let key = threadID.lowercased()
        let now = Date()

        lock.lock()
        let cached = codexCacheByID[key]
        let cacheAge = now.timeIntervalSince(codexCacheLoadedAt)
        lock.unlock()

        if let cached, !forceRefresh, cacheAge < 15.0, cached.bestTitle != nil {
            return cached
        }

        let codexDir = homeDir.appendingPathComponent(".codex", isDirectory: true)
        let indexURL = codexDir.appendingPathComponent("session_index.jsonl")
        let indexMap = loadCodexSessionIndexIfChanged(url: indexURL, fingerprint: fileFingerprint(for: indexURL))

        var resolved: CodexThreadInfo? = nil
        if let dbURL = latestCodexStateDBURL(in: codexDir) {
            resolved = queryCodexThreadFromDB(dbURL: dbURL, threadID: key, indexNames: indexMap)
        }
        if resolved == nil, let indexName = indexMap[key] {
            resolved = CodexThreadInfo(
                threadID: key,
                name: indexName,
                firstUserMessage: nil,
                cwd: nil,
                rolloutPath: nil,
                model: nil,
                isArchived: false,
                hasUserEvent: true,
                isSubagent: false
            )
        }

        if let resolved {
            lock.lock()
            codexCacheByID[key] = resolved
            lock.unlock()
        }
        return resolved ?? cached
    }

    /// A live list must not resurrect index-only entries after deletion or archive.
    func interactiveCodexThreads(in root: URL) -> [CodexThreadInfo] {
        guard let db = latestCodexStateDBURL(in: root) else { return [] }
        return Array(loadCodexThreadsFromDB(dbURL: db, indexNames: [:], limit: 400,
            whereClause: "archived = 0 AND source IN ('vscode','cli','appServer')").values)
    }

    private func latestCodexStateDBURL(in codexDir: URL) -> URL? {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: codexDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        var candidates: [(url: URL, version: Int, mtime: TimeInterval)] = []
        for item in items {
            let name = item.lastPathComponent
            guard name.hasPrefix("state_"), name.hasSuffix(".sqlite") else { continue }
            let middle = name.dropFirst("state_".count).dropLast(".sqlite".count)
            let version = Int(middle) ?? -1
            let mtime = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate?.timeIntervalSince1970 ?? 0
            candidates.append((item, version, mtime))
        }

        return candidates
            .sorted { lhs, rhs in
                if lhs.version != rhs.version { return lhs.version > rhs.version }
                return lhs.mtime > rhs.mtime
            }
            .first?
            .url
    }

    private func fileFingerprint(for url: URL) -> FileFingerprint? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mtime = attrs[.modificationDate] as? Date else {
            return nil
        }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        return FileFingerprint(path: url.path, mtime: mtime.timeIntervalSince1970, size: size)
    }

    private func loadCodexSessionIndexIfChanged(url: URL, fingerprint: FileFingerprint?) -> [String: String] {
        guard let fingerprint else { return [:] }
        lock.lock()
        if codexIndexFingerprint == fingerprint {
            let cached = codexIndexNames
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var map: [String: String] = [:]
        for line in content.split(whereSeparator: \.isNewline) {
            guard line.first == "{",
                  let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = obj["id"] as? String,
                  let rawName = obj["thread_name"] as? String else {
                continue
            }
            let cleaned = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                map[id.lowercased()] = cleaned
            }
        }

        lock.lock()
        codexIndexNames = map
        codexIndexFingerprint = fingerprint
        lock.unlock()
        return map
    }

    private func loadCodexThreadsFromDB(
        dbURL: URL,
        indexNames: [String: String],
        limit: Int,
        whereClause: String? = nil
    ) -> [String: CodexThreadInfo] {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(dbURL.path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return [:]
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 150)

        let sql = codexThreadsSelectSQL(db: db, whereClause: whereClause, limit: limit)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return [:]
        }
        defer { sqlite3_finalize(stmt) }

        var result: [String: CodexThreadInfo] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let info = readCodexThreadRow(stmt: stmt, indexNames: indexNames) {
                result[info.threadID] = info
            }
        }
        return result
    }

    private func queryCodexThreadFromDB(
        dbURL: URL,
        threadID: String,
        indexNames: [String: String]
    ) -> CodexThreadInfo? {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(dbURL.path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 150)

        let sql = codexThreadsSelectSQL(db: db, whereClause: "LOWER(id) = ?", limit: 1)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, threadID.lowercased(), -1, transient)

        if sqlite3_step(stmt) == SQLITE_ROW {
            return readCodexThreadRow(stmt: stmt, indexNames: indexNames)
        }
        return nil
    }

    private func codexThreadsSelectSQL(db: OpaquePointer, whereClause: String?, limit: Int) -> String {
        var columns = Set<String>()
        var pragmaStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA table_info(threads);", -1, &pragmaStmt, nil) == SQLITE_OK,
           let pragmaStmt {
            defer { sqlite3_finalize(pragmaStmt) }
            while sqlite3_step(pragmaStmt) == SQLITE_ROW {
                if let colPtr = sqlite3_column_text(pragmaStmt, 1) {
                    columns.insert(String(cString: colPtr).lowercased())
                }
            }
        }

        let nameExpr = columns.contains("name") ? "name" : "NULL"
        let titleExpr = columns.contains("title") ? "title" : "NULL"
        let firstMsgExpr = columns.contains("first_user_message") ? "first_user_message" : "NULL"
        let previewExpr = columns.contains("preview") ? "preview" : "NULL"
        let cwdExpr = columns.contains("cwd") ? "cwd" : "NULL"
        let rolloutExpr = columns.contains("rollout_path") ? "rollout_path" : "NULL"
        let modelExpr = columns.contains("model") ? "model" : "NULL"
        let archivedExpr = columns.contains("archived") ? "archived" : "0"
        let hasUserExpr = columns.contains("has_user_event") ? "has_user_event" : "1"
        let sourceExpr = columns.contains("source") ? "source" : "''"
        let orderClause = columns.contains("updated_at") ? " ORDER BY updated_at DESC" : ""
        let whereSQL = whereClause.map { " WHERE \($0)" } ?? ""

        return """
        SELECT id, \(nameExpr), \(titleExpr), \(firstMsgExpr), \(previewExpr),
               \(cwdExpr), \(rolloutExpr), \(modelExpr), \(archivedExpr),
               \(hasUserExpr), \(sourceExpr)
        FROM threads\(whereSQL)\(orderClause) LIMIT \(limit);
        """
    }

    private func readCodexThreadRow(stmt: OpaquePointer, indexNames: [String: String]) -> CodexThreadInfo? {
        func colString(_ index: Int32) -> String? {
            guard let ptr = sqlite3_column_text(stmt, index) else { return nil }
            let value = String(cString: ptr).trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }

        guard let rawID = colString(0) else { return nil }
        let id = rawID.lowercased()
        let dbName = colString(1)
        let rawTitle = colString(2)
        let rawFirstUser = colString(3)
        let rawPreview = colString(4)
        let cwd = colString(5)
        let rolloutPath = colString(6)
        let model = colString(7)
        let archived = sqlite3_column_int(stmt, 8) != 0
        let hasUserEvent = sqlite3_column_int(stmt, 9) != 0
        let source = (colString(10) ?? "").lowercased()

        let resolvedName = dbName ?? indexNames[id]
        let cleanedPrompt = Self.cleanCodexUserPrompt(rawFirstUser)
            ?? Self.cleanCodexUserPrompt(rawTitle)
            ?? Self.cleanCodexUserPrompt(rawPreview)

        return CodexThreadInfo(
            threadID: id,
            name: resolvedName,
            firstUserMessage: cleanedPrompt,
            cwd: cwd,
            rolloutPath: rolloutPath,
            model: model,
            isArchived: archived,
            hasUserEvent: hasUserEvent,
            isSubagent: source.contains("subagent")
        )
    }

    private static func unescapeJSONString(_ raw: String) -> String? {
        let wrapped = "\"\(raw)\""
        guard let data = wrapped.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(String.self, from: data) else {
            return raw.isEmpty ? nil : raw
        }
        return decoded.isEmpty ? nil : decoded
    }

    // MARK: - Claude Desktop Local Session Resolution

    /// Non-blocking cache lookup safe to call from `@MainActor` during 1s UI reconciliation.
    func cachedClaudeDesktopSession(cliSessionID: String) -> ClaudeDesktopSessionInfo? {
        let key = cliSessionID.lowercased()
        lock.lock()
        let hit = claudeCacheByCLI[key]
        lock.unlock()
        return hit
    }

    /// Background cache warmer called from `ProcessScanner.scan()` on a utility queue.
    func warmClaudeDesktopCacheIfNeeded() {
        let now = Date()
        lock.lock()
        let age = now.timeIntervalSince(claudeCacheLoadedAt)
        lock.unlock()
        guard age >= 20.0 else { return }

        let freshMap = scanClaudeDesktopSessions()
        lock.lock()
        claudeCacheByCLI = freshMap
        claudeCacheLoadedAt = Date()
        lock.unlock()
    }

    /// Maps a Claude Code CLI UUID (e.g. `2894887c-...`) to its Claude Desktop `local_...` session ID & title.
    func resolveClaudeDesktopSession(cliSessionID: String, forceRefresh: Bool = false) -> ClaudeDesktopSessionInfo? {
        let key = cliSessionID.lowercased()
        let now = Date()

        lock.lock()
        let cached = claudeCacheByCLI[key]
        let cacheAge = now.timeIntervalSince(claudeCacheLoadedAt)
        lock.unlock()

        if let cached, !forceRefresh, cacheAge < 25.0 {
            return cached
        }
        if !forceRefresh && cacheAge < 2.0 && cached == nil {
            return nil
        }

        // Fast-path check for `local_<cliSessionID>.json` before full scan
        if let direct = findClaudeSessionDirect(cliSessionID: key) {
            lock.lock()
            claudeCacheByCLI[key] = direct
            lock.unlock()
            return direct
        }

        // Full bounded scan across Claude-3p and Claude session directories (depth <= 3)
        let freshMap = scanClaudeDesktopSessions()
        lock.lock()
        claudeCacheByCLI = freshMap
        claudeCacheLoadedAt = Date()
        let resolved = freshMap[key]
        lock.unlock()
        return resolved
    }

    /// Also supports looking up a Claude Desktop session when we only have a `local_...` ID.
    func resolveClaudeDesktopSession(localSessionID: String) -> ClaudeDesktopSessionInfo? {
        guard isLocalClaudeSessionID(localSessionID) else { return nil }
        let now = Date()
        lock.lock()
        let cacheAge = now.timeIntervalSince(claudeCacheLoadedAt)
        let hit = claudeCacheByCLI.values.first(where: { $0.localSessionID == localSessionID })
        lock.unlock()
        if let hit, cacheAge < 25.0 { return hit }

        let freshMap = scanClaudeDesktopSessions()
        lock.lock()
        claudeCacheByCLI = freshMap
        claudeCacheLoadedAt = Date()
        let resolved = freshMap.values.first(where: { $0.localSessionID == localSessionID })
        lock.unlock()
        return resolved
    }

    private func claudeSessionRoots() -> [(url: URL, isCowork: Bool)] {
        let appSupport = homeDir.appendingPathComponent("Library/Application Support", isDirectory: true)
        return [
            (appSupport.appendingPathComponent("Claude-3p/claude-code-sessions", isDirectory: true), false),
            (appSupport.appendingPathComponent("Claude/claude-code-sessions", isDirectory: true), false),
            (appSupport.appendingPathComponent("Claude-3p/local-agent-mode-sessions", isDirectory: true), true),
            (appSupport.appendingPathComponent("Claude/local-agent-mode-sessions", isDirectory: true), true)
        ]
    }

    private func findClaudeSessionDirect(cliSessionID: String) -> ClaudeDesktopSessionInfo? {
        let fm = FileManager.default
        let targetFilename = "local_\(cliSessionID).json"

        for (root, isCowork) in claudeSessionRoots() {
            guard let accounts = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for acct in accounts {
                guard let orgs = try? fm.contentsOfDirectory(
                    at: acct,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }

                for org in orgs {
                    let candidate = org.appendingPathComponent(targetFilename)
                    if fm.fileExists(atPath: candidate.path),
                       let parsed = parseClaudeDesktopSessionFile(url: candidate, isCowork: isCowork) {
                        return parsed
                    }
                }
            }
        }
        return nil
    }

    private func scanClaudeDesktopSessions() -> [String: ClaudeDesktopSessionInfo] {
        let fm = FileManager.default
        var result: [String: ClaudeDesktopSessionInfo] = [:]
        var seenPaths = Set<String>()

        lock.lock()
        var localFileCache = claudeFileCache
        lock.unlock()

        for (root, isCowork) in claudeSessionRoots() {
            guard let accounts = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for acct in accounts {
                guard let orgs = try? fm.contentsOfDirectory(
                    at: acct,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }

                for org in orgs {
                    guard let items = try? fm.contentsOfDirectory(
                        at: org,
                        includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
                        options: [.skipsHiddenFiles]
                    ) else { continue }

                    for item in items {
                        let name = item.lastPathComponent
                        guard name.hasPrefix("local_"), name.hasSuffix(".json") else { continue }
                        let path = item.path
                        seenPaths.insert(path)

                        let vals = try? item.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                        let mtime = vals?.contentModificationDate?.timeIntervalSince1970 ?? 0
                        let fileSize = vals?.fileSize ?? -1

                        let info: ClaudeDesktopSessionInfo?
                        if let cached = localFileCache[path],
                           cached.mtime == mtime,
                           cached.fileSize == fileSize {
                            info = cached.info
                        } else {
                            let parsed = parseClaudeDesktopSessionFile(url: item, isCowork: isCowork)
                            localFileCache[path] = CachedClaudeSessionFile(
                                mtime: mtime,
                                fileSize: fileSize,
                                info: parsed
                            )
                            info = parsed
                        }

                        if let info {
                            let cliKey = info.cliSessionID.lowercased()
                            // Prefer non-cowork code sessions if both exist
                            if result[cliKey] == nil || (!info.isCowork && result[cliKey]?.isCowork == true) {
                                result[cliKey] = info
                            }
                        }
                    }
                }
            }
        }

        if localFileCache.count > seenPaths.count {
            localFileCache = localFileCache.filter { seenPaths.contains($0.key) }
        }
        lock.lock()
        claudeFileCache = localFileCache
        lock.unlock()

        return result
    }

    private func parseClaudeDesktopSessionFile(url: URL, isCowork: Bool) -> ClaudeDesktopSessionInfo? {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessionID = obj["sessionId"] as? String,
              sessionID.hasPrefix("local_"),
              let cliSessionID = obj["cliSessionId"] as? String,
              !cliSessionID.isEmpty else {
            return nil
        }

        let rawTitle = (obj["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (rawTitle?.isEmpty == false) ? rawTitle : nil
        let cwd = (obj["originCwd"] as? String) ?? (obj["cwd"] as? String)
        return ClaudeDesktopSessionInfo(
            localSessionID: sessionID,
            cliSessionID: cliSessionID,
            title: title,
            cwd: cwd,
            isCowork: isCowork,
            isArchived: (obj["isArchived"] as? Bool) ?? false
        )
    }

    // MARK: - Antigravity Conversation Title Resolution

    func resolveAntigravityConversation(conversationID: String, forceRefresh: Bool = false) -> AntigravityConversationInfo? {
        let key = conversationID.lowercased()
        let now = Date()

        lock.lock()
        if !forceRefresh, let entry = agyCacheByID[key], now.timeIntervalSince(entry.fetchedAt) < 8.0 {
            lock.unlock()
            return entry.info
        }
        lock.unlock()

        let annotationTitle = readAntigravityAnnotationTitle(conversationID: key)
        let dbPair = readAntigravitySummaryFromDB(conversationID: key)

        let info = AntigravityConversationInfo(
            conversationID: key,
            title: annotationTitle ?? dbPair.title,
            preview: dbPair.preview
        )

        lock.lock()
        agyCacheByID[key] = (info, now)
        lock.unlock()

        return info.bestTitle != nil ? info : nil
    }

    private func readAntigravityAnnotationTitle(conversationID: String) -> String? {
        let pbtxtURL = homeDir
            .appendingPathComponent(".gemini/antigravity/annotations", isDirectory: true)
            .appendingPathComponent("\(conversationID).pbtxt")
        guard let content = try? String(contentsOf: pbtxtURL, encoding: .utf8), !content.isEmpty else {
            return nil
        }
        return parsePbtxtTitleField(content)
    }

    private func parsePbtxtTitleField(_ text: String) -> String? {
        // Format: title:"Session跳转窗口进入失败"  last_user_view_time:{...}
        guard let range = text.range(of: #"title:\s*""#, options: .regularExpression) else {
            return nil
        }
        var bytes: [UInt8] = []
        var idx = range.upperBound

        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "\"" {
                break
            }
            if ch == "\\" {
                let nextIdx = text.index(after: idx)
                guard nextIdx < text.endIndex else { break }
                let esc = text[nextIdx]
                switch esc {
                case "\"": bytes.append(UInt8(ascii: "\"")); idx = text.index(after: nextIdx)
                case "\\": bytes.append(UInt8(ascii: "\\")); idx = text.index(after: nextIdx)
                case "n":  bytes.append(UInt8(ascii: " "));  idx = text.index(after: nextIdx)
                case "r":  idx = text.index(after: nextIdx)
                case "t":  bytes.append(UInt8(ascii: " "));  idx = text.index(after: nextIdx)
                case "0"..."7":
                    // Protobuf text format uses 3-digit octal escapes for non-ASCII UTF-8 bytes
                    var oct = String(esc)
                    var cur = text.index(after: nextIdx)
                    for _ in 0..<2 where cur < text.endIndex && text[cur] >= "0" && text[cur] <= "7" {
                        oct.append(text[cur])
                        cur = text.index(after: cur)
                    }
                    if let val = UInt8(oct, radix: 8) {
                        bytes.append(val)
                    }
                    idx = cur
                default:
                    bytes.append(contentsOf: String(esc).utf8)
                    idx = text.index(after: nextIdx)
                }
            } else {
                bytes.append(contentsOf: String(ch).utf8)
                idx = text.index(after: idx)
            }
        }

        let decoded = String(bytes: bytes, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (decoded?.isEmpty == false) ? decoded : nil
    }

    private func readAntigravitySummaryFromDB(conversationID: String) -> (title: String?, preview: String?) {
        let dbPath = homeDir
            .appendingPathComponent(".gemini/antigravity/conversation_summaries.db")
            .path
        guard FileManager.default.fileExists(atPath: dbPath) else {
            return (nil, nil)
        }

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(dbPath, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return (nil, nil)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)

        let sql = "SELECT title, preview FROM conversation_summaries WHERE conversation_id = ? LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return (nil, nil)
        }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, conversationID, -1, transient)

        if sqlite3_step(stmt) == SQLITE_ROW {
            let t = sqlite3_column_text(stmt, 0).map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
            let p = sqlite3_column_text(stmt, 1).map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
            return (
                title: (t?.isEmpty == false) ? t : nil,
                preview: (p?.isEmpty == false) ? p : nil
            )
        }
        return (nil, nil)
    }
}
