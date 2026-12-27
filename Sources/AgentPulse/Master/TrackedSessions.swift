import Foundation

/// What a session last reported. AgentPulse writes it down when the session stops, without asking a model, so what
/// Pulse knows about a project does not depend on what a conversation remembers.
struct TrackedSession: Codable, Equatable {
    let id: String
    var agent: AgentKind
    var project: String
    var title: String
    var goal: String?
    var outcome: String?
    var failed: Bool
    var cwd: String?
    var transcriptPath: String?
    var updatedAt: Date

    /// One readable line. Agents say the result first, so the start is what matters.
    static func line(_ text: String?, limit: Int = 160) -> String? {
        let flat = (text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        guard !flat.isEmpty else { return nil }
        return flat.count > limit ? flat.prefix(limit - 1) + "…" : flat
    }
}

/// One session as Pulse sees it in a tool result.
struct SessionRow: Encodable, Equatable {
    struct Match: Encodable, Equatable { let n: Int, role: String, text: String }
    enum Status: String, Encodable { case waiting, running, error, idle }

    let id: String
    let agent: String
    var project: String
    var title: String
    var status = Status.idle
    var updated: Date
    var goal: String?
    var last: String?
    /// The question that is open right now, as shown to the user.
    var question: String?
    /// What a running session is doing.
    var now: String?
    var matches: [Match]?
    var path: String?
    var cwd: String?

    private enum CodingKeys: String, CodingKey { case id, agent, project, title, status, updated, goal, last, question, now, matches }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder(), format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm"
        encoder.dateEncodingStrategy = .formatted(format)
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()
}

/// Reads what was said in a session, from the record its own app keeps. It never writes, and it leaves out tool
/// output: a record is often many megabytes for a few kilobytes of conversation.
actor SessionReader {
    struct Page: Encodable, Equatable {
        struct Message: Encodable, Equatable { let n: Int, role: String, at: Date, text: String }
        var session: SessionRow
        let total: Int
        let messages: [Message]
        /// Where the previous page starts. Nil at the beginning.
        let before: Int?
    }

    private struct Loaded {
        let file: NativeFile
        let transcript: NativeTranscript
        let messages: [NativeMessage]
    }

    /// The tools answered from here. They only read, so they work even while the user is just asking about a card.
    static let commands = ["find_sessions", "read_session"]
    static let pageSize = 16_000, messageSize = 6_000
    private let history: NativeHistory
    private var loaded = [String: Loaded]()

    init(history: NativeHistory = NativeHistory()) { self.history = history }

    /// Every Codex and Claude session that is not archived.
    func catalog() async -> [NativeSession] { await history.scan(selected: nil, sharing: [], aliases: [:]) }

    func page(of row: SessionRow, saying said: [NativeMessage]? = nil, before: Int?, around: Int?) -> Page {
        let all = said ?? messages(of: row)
        var first: Int, end: Int
        if let around {
            first = min(max(0, around - 2), all.count)
            end = min(all.count, max(first, around + 4))
        } else {
            end = min(max(0, before ?? all.count), all.count)
            first = end
            var size = 0
            while first > 0 {
                size += min(all[first - 1].text.count, Self.messageSize)
                if size > Self.pageSize && first < end { break }
                first -= 1
            }
        }
        let shown = (first..<end).map { n -> Page.Message in
            // Only the message that was asked for by number is given in full.
            let limit = n == around ? Self.pageSize : Self.messageSize, text = all[n].text
            return .init(n: n, role: all[n].role, at: all[n].date, text: text.count > limit ? text.prefix(limit) + "… (\(text.count - limit) more characters)" : text)
        }
        return Page(session: row, total: all.count, messages: shown, before: first > 0 ? first : nil)
    }

    /// Looks for messages that contain every word, newest session first. Stops when time is up and says how far it got.
    func search(_ query: String, in rows: [SessionRow], seconds: TimeInterval = 5) -> (found: [SessionRow], searched: Int) {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        func has(_ text: String?) -> Bool { text.map { text in words.allSatisfy { text.contains($0) } } ?? false }
        let deadline = Date().addingTimeInterval(seconds)
        var found = [SessionRow](), searched = 0
        for var row in rows {
            guard Date() < deadline else { break }
            searched += 1
            let hits = messages(of: row).enumerated().filter { has($0.element.text.lowercased()) }.suffix(3)
            row.matches = hits.isEmpty ? nil : hits.map { .init(n: $0.offset, role: $0.element.role, text: Self.snippet($0.element.text, words[0])) }
            if row.matches != nil || has([row.id, row.project, row.title, row.goal, row.last, row.question].compactMap { $0 }.joined(separator: "\n").lowercased()) {
                found.append(row)
            }
        }
        let known = Set(rows.compactMap(\.path))
        loaded = loaded.filter { known.contains($0.key) }
        return (found, searched)
    }

    private static func snippet(_ text: String, _ word: String) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard flat.count > 240, let range = flat.range(of: word, options: .caseInsensitive) else { return String(flat.prefix(240)) }
        let start = flat.index(range.lowerBound, offsetBy: -80, limitedBy: flat.startIndex) ?? flat.startIndex
        let end = flat.index(start, offsetBy: 240, limitedBy: flat.endIndex) ?? flat.endIndex
        return (start > flat.startIndex ? "…" : "") + flat[start..<end] + (end < flat.endIndex ? "…" : "")
    }

    func messages(of row: SessionRow) -> [NativeMessage] {
        guard let path = row.path, let file = NativeFile(path) else { return [] }
        if let old = loaded[path], old.file == file { return old.messages }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return [] }
        if row.agent == AgentKind.agy.rawValue {
            let messages = Self.antigravity(data, file)
            loaded[path] = Loaded(file: file, transcript: NativeTranscript(), messages: messages)
            return messages
        }
        var session = NativeSession(id: row.id, provider: row.agent, nativeID: String(row.id.dropFirst(row.agent.count + 1)), cwd: row.cwd ?? "/",
                                    title: "", updatedAt: file.modified, file: file)
        // A session that is still being written continues from where the last read stopped.
        var transcript = loaded[path]?.transcript ?? NativeTranscript(anyFolder: true)
        transcript.update(data, into: &session)
        loaded[path] = Loaded(file: file, transcript: transcript, messages: session.messages)
        return session.messages
    }

    /// Antigravity wraps what the user typed in tags and adds its own settings after it.
    static func antigravity(_ data: Data, _ file: NativeFile) -> [NativeMessage] {
        let format = ISO8601DateFormatter()
        return data.split(separator: 10).enumerated().compactMap { n, line in
            guard let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any], var text = row["content"] as? String else { return nil }
            let role: String
            switch row["type"] as? String {
            case "USER_INPUT":
                role = "user"
                if let start = text.range(of: "<USER_REQUEST>"), let end = text.range(of: "</USER_REQUEST>", range: start.upperBound..<text.endIndex) {
                    text = String(text[start.upperBound..<end.lowerBound])
                }
            case "PLANNER_RESPONSE": role = "assistant"
            default: return nil
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return NativeMessage(id: "\(n)", role: role, text: text, date: (row["created_at"] as? String).flatMap(format.date(from:)) ?? file.modified)
        }
    }
}

// MARK: - What Pulse is told and what it can look up

extension WorkstreamEngine {
    /// Called for every stop, question and error, before Pulse decides anything.
    func track(_ event: TriageEngine.LiveSessionEvent) {
        let old = tracked[event.sessionID]
        let row = TrackedSession(
            id: event.sessionID, agent: event.agent, project: projectName(cwd: event.cwd, sessionID: event.sessionID) ?? event.projectName,
            title: sessionName(sessionID: event.sessionID, agent: event.agent, fallback: old?.title ?? event.projectName),
            goal: TrackedSession.line(Self.shownPrompt(event.userPrompt)) ?? old?.goal,
            outcome: TrackedSession.line(event.eventKind == "error" ? event.errorMessage ?? event.lastAssistantMessage : event.lastAssistantMessage) ?? old?.outcome,
            failed: event.eventKind == "error", cwd: event.cwd ?? old?.cwd, transcriptPath: event.transcriptPath ?? old?.transcriptPath, updatedAt: event.createdAt)
        tracked[event.sessionID] = row
        database.saveTrackedSession(row)
    }

    /// The repository a folder belongs to. Worktrees go by the name of their repository.
    private func projectName(cwd: String?, sessionID: String?) -> String? {
        if let cwd, let match = workstreams.first(where: { $0.repoPath == cwd }) { return match.projectName }
        if let sessionID, let match = workstreams.first(where: { $0.sessionIDs.contains(sessionID) }) { return match.projectName }
        return cwd.map { ProjectNaming.repository(at: $0) ?? ProjectNaming.name(forPath: $0) }
    }

    /// Everything the user can see in the Inbox and on the Sessions page, newest first. Archived sessions are left out.
    /// Sessions that did nothing since the app opened are known from the last lookup.
    func sessionRows() -> [SessionRow] {
        let own = Self.allPersistedMasterSessionIDs()
        var rows = [String: SessionRow]()
        for session in catalog {
            guard let id = session.hostID else { continue }
            rows[id] = SessionRow(id: id, agent: session.provider, project: projectName(cwd: session.cwd, sessionID: nil) ?? session.cwd,
                                  title: TrackedSession.line(session.title, limit: 80) ?? id, updated: session.updatedAt, path: session.file?.path, cwd: session.cwd)
        }
        for (id, known) in tracked where !isArchivedSession(sessionID: id, agent: known.agent) {
            var row = rows[id] ?? SessionRow(id: id, agent: known.agent.rawValue, project: known.project, title: known.title, updated: known.updatedAt, cwd: known.cwd)
            row.project = known.project
            row.goal = known.goal
            row.last = known.outcome
            row.status = known.failed ? .error : .idle
            row.updated = max(row.updated, known.updatedAt)
            row.path = row.path ?? known.transcriptPath
            rows[id] = row
        }
        for live in store?.sessions ?? [] where !live.id.hasPrefix("proc-") && !isArchivedSession(sessionID: live.id, agent: live.agent) {
            var row = rows[live.id] ?? SessionRow(id: live.id, agent: live.agent.rawValue, project: projectName(cwd: live.cwd, sessionID: live.id) ?? live.projectName,
                title: sessionName(sessionID: live.id, agent: live.agent, fallback: live.projectName), updated: live.updatedAt, cwd: live.cwd)
            row.path = row.path ?? live.transcriptPath
            switch live.status {
            case .thinking, .tool: (row.status, row.now) = (.running, TrackedSession.line(live.displaySubtitle))
            case .waiting: (row.status, row.question) = (.waiting, TrackedSession.line(live.questionExcerpt ?? live.displaySubtitle, limit: 400))
            case .error: (row.status, row.last) = (.error, TrackedSession.line(live.errorMessage) ?? row.last)
            case .done, .idle: break
            }
            if live.status.isActive { row.updated = max(row.updated, live.updatedAt) }
            rows[live.id] = row
        }
        for card in pendingCards where card.isPulseDraft != true {
            guard let id = card.sessionID, rows[id] != nil else { continue }
            rows[id]?.status = .waiting
            rows[id]?.question = card.headline
        }
        for (id, row) in rows where row.agent == AgentKind.agy.rawValue {
            rows[id]?.path = row.path.map(TranscriptTailReader.resolveFullTranscriptPath)
        }
        return rows.values.filter { !own.contains($0.id) }.sorted { ($0.updated, $0.id) > ($1.updated, $1.id) }
    }

    /// Sent with every message to Pulse. Short, because each copy stays in the conversation: open questions and what is
    /// running. What sessions reported is in the conversation already, and the rest is one lookup away.
    func pulseState(now: Date = Date()) -> String {
        let rows = sessionRows()
        return MasterPrompts.state(waiting: rows.filter { $0.status == .waiting }, running: rows.filter { $0.status == .running }, now: now)
    }

    /// Answers a tool that only reads. Nil for every other command. Asking about a card may use these too.
    func lookUp(_ request: MasterControlRequest) async -> MasterControlResponse? {
        func reply(_ body: some Encodable) -> MasterControlResponse {
            let json = (try? SessionRow.encoder.encode(body)).map { String(decoding: $0, as: UTF8.self) }
            return .init(ok: json != nil, status: json == nil ? "error" : "executed", message: json == nil ? MasterPrompts.Result.unavailable : "ok", approvalId: nil, payloadJSON: json)
        }
        let command = request.command.lowercased()
        guard SessionReader.commands.contains(command) else { return nil }
        guard lookupsLeft > 0 else {
            return .init(ok: false, status: "denied", message: MasterPrompts.Result.lookedEnough, approvalId: nil, payloadJSON: nil)
        }
        lookupsLeft -= 1
        showLookup(request)
        switch command {
        case "find_sessions":
            struct Found: Encodable { let sessions: [SessionRow]; let more: Int?; let note: String? }
            catalog = await reader.catalog()
            var rows = sessionRows()
            if let project = request.project?.lowercased(), !project.isEmpty { rows.removeAll { !$0.project.lowercased().contains(project) && $0.cwd?.lowercased().contains(project) != true } }
            if let status = request.status, !status.isEmpty { rows.removeAll { $0.status.rawValue != status } }
            var note: String?
            if let query = request.query?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty {
                let result = await reader.search(query, in: rows)
                note = MasterPrompts.Result.searched(result.searched, of: rows.count)
                rows = result.found
            }
            return reply(Found(sessions: Array(rows.prefix(20)), more: rows.count > 20 ? rows.count - 20 : nil, note: note))
        case "read_session" where request.sessionId?.lowercased() == "pulse":
            let row = SessionRow(id: "pulse", agent: "pulse", project: "Pulse", title: "Your conversation with the user", updated: chat.last?.createdAt ?? Date())
            return reply(await reader.page(of: row, saying: chat.record, before: request.before, around: request.around))
        case "read_session":
            catalog = await reader.catalog()
            guard let id = request.sessionId, let row = sessionRows().first(where: { $0.id == id }) else {
                return .init(ok: false, status: "error", message: MasterPrompts.Result.notFound, approvalId: nil, payloadJSON: nil)
            }
            return reply(await reader.page(of: row, before: request.before, around: request.around))
        default: return nil
        }
    }
}
