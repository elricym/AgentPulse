import Foundation

/// Go and the native CLIs use realpath. Foundation alone shortens /private/tmp to /tmp.
func nativePath(_ path: String) -> String {
    guard path.hasPrefix("/"), let actual = realpath(path, nil) else { return path }
    defer { free(actual) }
    return String(cString: actual)
}

extension NativeSession {
    /// The transcript has an open turn. On its own that does not say whether anyone is still working on it.
    static let working = "正在处理"
    /// Another client held the conversation, so nothing was handed over.
    static let unsent = "未发送"
    static let needsMac = "等你在 Mac 上确认"
    static let unfinished = "上一轮未完成"

    /// Tells an agent at work from one that waits for the user or stopped without finishing.
    func progress(live: AgentStatus?, now: Date = Date()) -> String {
        guard state == Self.working, !busy else { return state }
        switch daemon {
        case .waiting: return Self.needsMac
        case .active: return Self.working
        default: break
        }
        switch live {
        case .waiting: return Self.needsMac
        case .thinking, .tool: return Self.working
        case .error: return "出错了"
        default: return now.timeIntervalSince(updatedAt) < 120 ? Self.working : Self.unfinished
        }
    }
}

struct NativeMessage: Identifiable, Equatable, Sendable {
    let id: String
    var role: String
    var text: String
    var date: Date
}

struct NativeSession: Equatable, Identifiable, Sendable {
    let id: String
    var provider: String
    var nativeID: String?
    var cwd: String
    var title: String
    var messages: [NativeMessage] = []
    var updatedAt: Date
    var state: String = "加载中"
    var busy = false
    var canReply = false
    var error: String?
    var file: NativeFile?
    /// Set while the Codex shared daemon holds this thread. Replies then run with the session's own permissions.
    var daemon: CodexDaemon.Status?
    /// The sandbox of the latest turn, as recorded by Codex.
    var sandbox: String?
    /// The running turn a message can be added to.
    var openTurn: String? {
        guard case .active(let turn) = daemon, state == Self.working, !busy else { return nil }
        return turn
    }
    /// When a message the daemon accepted was sent. Set until the next attempt.
    var acceptedAt: Date?
    /// The owner keeps writing the transcript, so a fresh scan would erase the news that an accepted message
    /// was lost. Keep it until any later user input shows that the message arrived or the talk moved on.
    mutating func keepFailure(of old: NativeSession) {
        guard let sent = old.acceptedAt, let error = old.error,
              !messages.contains(where: { $0.role == "user" && $0.date >= sent }) else { return }
        self.error = error
        acceptedAt = sent
    }
    /// What a reply sent from here may do. Nil keeps AgentPulse's own restricted default.
    var inheritedAccess: String? {
        guard daemon != nil else { return nil }
        switch sandbox {
        case "danger-full-access": return T("沿用原会话权限 · 上一轮可修改任何文件", "Same permissions as the session · last turn could change any file")
        case "workspace-write": return T("沿用原会话权限 · 上一轮可修改项目文件", "Same permissions as the session · last turn could change project files")
        case "read-only": return T("沿用原会话权限 · 上一轮只读", "Same permissions as the session · last turn was read-only")
        default: return T("沿用原会话权限", "Same permissions as the session")
        }
    }
    var hostID: String? { nativeID.map { "\(provider)-\($0)" } }
    var version = UUID()
    var mobileID: String { "native:\(id):\(version)" }
}

/// Compare the file identity too. A fork, rewrite or truncate may keep the same size.
struct NativeFile: Equatable, Sendable {
    let path: String
    let size: Int
    let modified: Date
    let inode: UInt64

    init?(_ path: String) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let count = attrs[.size] as? Int, count > 0,
              let time = attrs[.modificationDate] as? Date,
              let number = attrs[.systemFileNumber] as? UInt64 else { return nil }
        self.path = path
        size = count
        modified = time
        inode = number
    }

    /// Nothing changed since, or, for an agent that is still writing, nothing but more of the same file.
    func isCurrent(growing: Bool = false) -> Bool {
        guard let now = NativeFile(path) else { return false }
        return now == self || growing && now.inode == inode && now.size >= size
    }
}

/// The display history contains only user input and visible assistant text. Never render
/// setup prompts, tool payloads, hidden reasoning, or another branch's Claude messages.
struct NativeTranscript {
    typealias Row = [String: Any]
    static func text(_ content: Any?) -> String {
        if let text = content as? String { return text }
        return (content as? [Row] ?? []).compactMap { block -> String? in
            guard (block["type"] as? String)?.lowercased() == "text" else { return nil }
            return block["text"] as? String
        }.joined(separator: "\n")
    }

    /// Reading a session may ignore that it moved to another folder. Replying to one must not, unless T3 runs it.
    private let anyFolder: Bool
    init(anyFolder: Bool = false) { self.anyFolder = anyFolder }

    private var messages = [NativeMessage]()
    private var parents = [String: String]()
    private var latest: String?
    private var seen = Set<String>()
    private var current = ""
    private var modern = false
    private var lastAnswer: String?
    private var sandbox: String?
    private var valid = false
    private var complete = false
    private var state = "结果未知"
    private var points: [(count: Int, state: String, complete: Bool, turn: String)] = []
    private var file: NativeFile?
    private var anchor = Data()
    private(set) var offset = 0

    private func canAppend(_ data: Data, to next: NativeFile?) -> Bool {
        guard let file, let next, file.path == next.path, file.inode == next.inode,
              next.size > file.size, offset <= data.count else { return false }
        return data.prefix(offset).suffix(anchor.count).elementsEqual(anchor)
    }

    /// A change at the cursor, file replacement or truncation invalidates the projection.
    mutating func update(_ data: Data, into result: inout NativeSession) {
        if !canAppend(data, to: result.file) { self = NativeTranscript(anyFolder: anyFolder) }
        file = result.file
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let claude = result.provider == "claude"
        var start = offset
        var incomplete = false
        while start < data.endIndex {
            let end = data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Int in
                guard let base = bytes.baseAddress,
                      let next = memchr(base + start, 10, bytes.count - start) else { return bytes.count }
                return UnsafeRawPointer(next) - base
            }
            let line = data[start..<end]
            start = min(data.endIndex, end + 1)
            guard !line.isEmpty else { offset = start; continue }
            guard let row = try? JSONSerialization.jsonObject(with: line) as? Row else {
                if end == data.endIndex { incomplete = true; break }
                offset = start
                continue
            }
            offset = start
            func append(_ id: String, _ role: String, _ text: String) {
                guard !text.isEmpty, seen.insert(id).inserted else { return }
                let date = (row["timestamp"] as? String).flatMap(format.date(from:)) ?? result.updatedAt
                messages.append(NativeMessage(id: id, role: role, text: text, date: date))
            }
            if claude {
                guard row["sessionId"] as? String == result.nativeID, row["isSidechain"] as? Bool != true,
                      let uuid = row["uuid"] as? String else { continue }
                if let parent = row["parentUuid"] as? String { parents[uuid] = parent }
                guard let role = row["type"] as? String, ["user", "assistant"].contains(role),
                      let message = row["message"] as? Row, row["isMeta"] as? Bool != true,
                      row["isCompactSummary"] as? Bool != true else { continue }
                latest = uuid
                if let path = row["cwd"] as? String { valid = anyFolder || path == result.cwd || nativePath(path) == result.cwd }
                let stop = message["stop_reason"] as? String
                complete = role == "assistant" && ["end_turn", "stop_sequence", "max_tokens"].contains(stop)
                state = complete ? "已完成" : NativeSession.working
                if stop == "max_tokens" { state = "输出已截断" }
                if row["isApiErrorMessage"] as? Bool == true { state = "失败"; complete = true }
                let body = Self.text(message["content"])
                if body.hasPrefix("<system-reminder>") || body.hasPrefix("<local-command-") { continue }
                append(uuid, role, body)
            } else {
                guard let payload = row["payload"] as? Row else { continue }
                if row["type"] as? String == "session_meta" {
                    let same = payload["id"] as? String == result.nativeID
                    valid = anyFolder ? valid || same : same && (payload["cwd"] as? String).map(nativePath) == result.cwd
                    continue
                }
                if row["type"] as? String == "turn_context" {
                    sandbox = (payload["sandbox_policy"] as? Row)?["type"] as? String
                    continue
                }
                guard row["type"] as? String == "event_msg" else { continue }
                let turn = payload["turn_id"] as? String ?? current
                switch payload["type"] as? String {
                case "task_started":
                    points.append((messages.count, state, complete, current))
                    current = turn
                    complete = false; state = NativeSession.working; lastAnswer = nil
                case "item_completed":
                    guard let item = payload["item"] as? Row, let id = item["id"] as? String,
                          let type = item["type"] as? String, ["UserMessage", "AgentMessage"].contains(type),
                          payload["thread_id"] as? String == result.nativeID else { continue }
                    modern = true
                    let body = Self.text(item["content"])
                    if type == "UserMessage" { append(id, "user", body) }
                    else {
                        append(id, "assistant", body)
                        if item["phase"] as? String != "commentary" && current == turn { lastAnswer = body }
                    }
                case "user_message" where !modern:
                    append("user-\(start)", "user", Self.text(payload["message"]))
                case "agent_message" where !modern:
                    let body = Self.text(payload["message"])
                    if payload["phase"] as? String != "commentary" { lastAnswer = body }
                    append("agent-\(start)", "assistant", body)
                case "task_complete" where turn == current:
                    let answer = Self.text(payload["last_agent_message"])
                    if answer != lastAnswer { append("final-\(turn)", "assistant", answer) }
                    complete = true
                    state = answer.isEmpty && (lastAnswer ?? "").isEmpty ? "结果未知" : "已完成"
                case "turn_aborted" where turn == current:
                    complete = true; state = "已停止"
                case "thread_rolled_back":
                    guard let count = payload["num_turns"] as? Int, count > 0 else { continue }
                    for _ in 0..<min(count, points.count) {
                        let point = points.removeLast()
                        messages.removeSubrange(point.count...)
                        state = point.state; complete = point.complete; current = point.turn
                    }
                    seen = Set(messages.map(\.id))
                    lastAnswer = nil
                default: break
                }
            }
        }
        anchor = Data(data.prefix(offset).suffix(512))
        var visible = messages
        if claude, var cursor = latest {
            var active = Set<String>()
            while active.insert(cursor).inserted, let parent = parents[cursor] { cursor = parent }
            visible.removeAll { !active.contains($0.id) }
        }
        guard valid else { result.state = "结果未知"; result.error = T("原生会话身份或目录已变化，请刷新。", "The session or its folder has changed. Refresh."); return }
        result.messages = visible
        result.sandbox = sandbox
        result.state = incomplete ? "同步中" : state
        result.canReply = !incomplete && complete && !visible.isEmpty
    }
}

/// Disk work is serialized off the main actor. Only the selected thread and explicitly
/// shared phone sessions are hydrated. Unchanged transcripts retain their native IDs.
actor NativeHistory {
    private let resolver: SessionMetadataResolver
    private let home: URL
    private let codex: URL
    private let claude: URL
    private let scope: String?
    private var headers = [String: (NativeFile, String, String)]()
    private var index = [String: NativeSession]()
    private var hydrated = [String: NativeSession]()
    private var projections = [String: NativeTranscript]()

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, scope: String? = nil,
         environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.home = home
        self.scope = scope
        resolver = SessionMetadataResolver(homeDir: home)
        codex = URL(fileURLWithPath: environment["CODEX_HOME"] ?? home.appendingPathComponent(".codex").path)
        claude = URL(fileURLWithPath: environment["CLAUDE_CONFIG_DIR"] ?? home.appendingPathComponent(".claude").path)
            .appendingPathComponent("projects")
    }

    private func claudeHeader(_ file: NativeFile, id: String) -> (String, String)? {
        if let saved = headers[file.path], saved.0 == file { return (saved.1, saved.2) }
        guard let handle = FileHandle(forReadingAtPath: file.path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 262144) else { return nil }
        var directory: String?
        var title = "Claude · \(id.prefix(8))"
        for line in data.split(separator: 10) {
            guard let row = try? JSONSerialization.jsonObject(with: line) as? NativeTranscript.Row,
                  row["sessionId"] as? String == id, row["isSidechain"] as? Bool != true,
                  let cwd = row["cwd"] as? String else { continue }
            directory = cwd
            if row["type"] as? String == "user", row["isMeta"] as? Bool != true,
               let message = row["message"] as? NativeTranscript.Row,
               let text = SessionMetadataResolver.cleanCodexUserPrompt(NativeTranscript.text(message["content"])) {
                title = text; break
            }
        }
        guard let directory else { return nil }
        headers[file.path] = (file, directory, title)
        return (directory, title)
    }

    private func claudeFiles() -> [NativeFile] {
        let fm = FileManager.default
        let projects = (try? fm.contentsOfDirectory(at: claude, includingPropertiesForKeys: nil)) ?? []
        var records = [NativeFile]()
        for project in projects where (try? project.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false {
            let files = (try? fm.contentsOfDirectory(at: project, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.pathExtension == "jsonl" && UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil {
                if let stamp = NativeFile(file.path) { records.append(stamp) }
            }
        }
        return records.sorted { $0.modified > $1.modified }
    }

    func scan(selected: String?, sharing: Set<String>, aliases: [String: String]) -> [NativeSession] {
        let excluded = WorkstreamEngine.allPersistedMasterSessionIDs()
        let root = home.appendingPathComponent(".agent-pulse").path
        var fresh = [String: NativeSession]()
        func add(_ provider: String, _ id: String, _ cwd: String, _ title: String, _ file: NativeFile) {
            let cwd = nativePath(cwd)
            let hostID = provider + "-" + id
            guard UUID(uuidString: id) != nil, cwd.hasPrefix("/"), !excluded.contains(hostID),
                  cwd != root, !cwd.hasPrefix(root + "/"), scope == nil || cwd == scope else { return }
            let key = aliases[hostID] ?? hostID
            guard fresh[key] == nil else { return }
            fresh[key] = NativeSession(id: key, provider: provider, nativeID: id, cwd: cwd,
                title: String(title.prefix(140)), updatedAt: file.modified, state: "本地会话", file: file)
        }
        for info in resolver.interactiveCodexThreads(in: codex) {
            guard let cwd = info.cwd, let title = info.bestTitle, let path = info.rolloutPath,
                  path.hasPrefix(codex.appendingPathComponent("sessions").path + "/"),
                  path.hasSuffix("-\(info.threadID).jsonl"), let stamp = NativeFile(path) else { continue }
            add("codex", info.threadID, cwd, title, stamp)
        }
        resolver.warmClaudeDesktopCacheIfNeeded()
        for (i, file) in claudeFiles().enumerated() {
            let id = URL(fileURLWithPath: file.path).deletingPathExtension().lastPathComponent
            let meta = resolver.cachedClaudeDesktopSession(cliSessionID: id)
            guard i < 100 || aliases["claude-" + id] != nil || selected == "claude-" + id,
                  meta?.isArchived != true, meta?.isCowork != true,
                  let (cwd, title) = claudeHeader(file, id: id) else { continue }
            add("claude", id, cwd, meta?.title ?? title, file)
        }
        index = fresh
        let list = fresh.values.sorted { $0.updatedAt > $1.updatedAt }
        let shared = Set(list.lazy.filter { sharing.contains($0.cwd) }.prefix(30).map(\.id))
        var loaded = [String: NativeSession]()
        let result = list.map { row -> NativeSession in
            guard row.id == selected || shared.contains(row.id) else { return row }
            if var old = hydrated[row.id], old.file == row.file && old.cwd == row.cwd {
                old.title = row.title
                loaded[row.id] = old
                return old
            }
            var session = row
            guard let file = session.file, let data = try? Data(contentsOf: URL(fileURLWithPath: file.path), options: .mappedIfSafe) else {
                session.state = "结果未知"; return session
            }
            guard data.count == file.size, NativeFile(file.path) == file else {
                session.state = "同步中"; return session
            }
            projections[row.id, default: NativeTranscript()].update(data, into: &session)
            loaded[row.id] = session
            return session
        }
        projections = projections.filter { loaded[$0.key] != nil }
        hydrated = loaded
        return result
    }

    /// The conversation of a session whose agent ended up in another folder or is writing right now. A scan leaves those out.
    func readAnywhere(_ session: NativeSession) -> NativeSession? {
        guard let path = session.file?.path, let file = NativeFile(path),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return nil }
        var session = session, transcript = NativeTranscript(anyFolder: true)
        session.file = file
        session.error = nil
        transcript.update(data, into: &session)
        return session
    }

    func validate(_ session: NativeSession, growing: Bool = false) -> Bool {
        guard let id = session.nativeID, let file = session.file,
              file.isCurrent(growing: growing), index[session.id]?.cwd == session.cwd else { return false }
        if session.provider == "codex" {
            return resolver.interactiveCodexThreads(in: codex).contains {
                $0.threadID == id && $0.rolloutPath == file.path && $0.cwd.map(nativePath) == session.cwd
            }
        }
        let meta = resolver.resolveClaudeDesktopSession(cliSessionID: id, forceRefresh: true)
        return meta?.isArchived != true && meta?.isCowork != true
    }
}
