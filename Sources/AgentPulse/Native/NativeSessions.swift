import Foundation
import Combine

/// A local ID is allocated before the provider answers. Only the mapping is persisted;
/// native conversation text and the authoritative end of a turn stay with the provider.
@MainActor final class NativeSessions: ObservableObject {
    static let shared = NativeSessions()
    @Published private(set) var sessions = [NativeSession]()
    private let history: NativeHistory
    private let mappingURL: URL
    private var aliases: [String: String]
    private var selected: String?
    private var sharing = Set<String>()
    private var jobs = [String: Task<Void, Never>]()
    private var scanTask: Task<Void, Never>?
    private var rescan = false
    private var revisions = [String: UUID]()
    private let model: String?
    private let scope: String?
    private let daemon: CodexDaemon
    private let t3: T3Delivery
    weak var store: StateStore?
    weak var engine: WorkstreamEngine?

    init(directory: URL? = nil, history: NativeHistory? = nil, daemon: CodexDaemon = .standard, t3: T3Delivery = T3Delivery()) {
        self.daemon = daemon
        self.t3 = t3
        let home = FileManager.default.homeDirectoryForCurrentUser
        var root = directory ?? home.appendingPathComponent(".agent-pulse")
        var project: String?
        var override: String?
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if directory == nil, let lab = env["PULSE_LAB_DIR"] {
            root = URL(fileURLWithPath: lab)
            project = env["PULSE_PROJECT"].map(nativePath) ?? ""
            override = env["PULSE_NATIVE_CODEX_MODEL"]
        }
        #endif
        scope = project
        model = override
        self.history = history ?? NativeHistory(scope: project)
        mappingURL = root.appendingPathComponent("native-sessions.json")
        aliases = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: mappingURL))) ?? [:]
    }

    #if DEBUG
    func showSample(_ sample: [NativeSession]) { sessions = sample }
    #endif

    func watch(_ id: String?) { selected = id; refresh() }
    func share(_ paths: Set<String>) { sharing = paths; refresh() }
    func refresh() { Task { await reload() } }

    func reload() async {
        if let scanTask {
            rescan = true
            await scanTask.value
            return
        }
        let task = Task { await self.refreshCatalog() }
        scanTask = task
        await task.value
    }

    private func refreshCatalog() async {
        repeat {
            rescan = false
            let before = revisions
            var snapshot = await history.scan(selected: selected, sharing: sharing, aliases: aliases)
            let statuses = await daemonStatuses(snapshot)
            for i in snapshot.indices { snapshot[i].daemon = snapshot[i].hostID.flatMap { statuses[$0] } }
            var pending = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
            var updated = [NativeSession]()
            for var row in snapshot {
                if let host = row.hostID, let mapped = aliases[host], mapped != row.id { rescan = true; continue }
                if let old = pending.removeValue(forKey: row.id) {
                    if old.busy || before[row.id] != revisions[row.id] { updated.append(old); continue }
                    if old.error != nil && old.file == row.file {
                        var kept = old
                        if (old.daemon == nil) != (row.daemon == nil) { kept.version = UUID() }
                        kept.daemon = row.daemon
                        updated.append(kept); continue
                    }
                    row.keepFailure(of: old)
                    // A new version also invalidates a phone reply written under other permissions.
                    if old.file == row.file && old.state == row.state && old.canReply == row.canReply &&
                        (old.daemon == nil) == (row.daemon == nil) {
                        row.version = old.version
                    }
                }
                updated.append(row)
            }
            // Keep provisional and failed requests even when no provider history exists yet.
            for row in pending.values where row.busy || row.file == nil || before[row.id] != revisions[row.id] {
                updated.append(row)
            }
            updated.sort { $0.updatedAt > $1.updatedAt }
            if sessions != updated { sessions = updated }
        } while rescan
        scanTask = nil
    }

    /// Only conversations with loaded text can be answered, so only those are looked up.
    private func daemonStatuses(_ rows: [NativeSession]) async -> [String: CodexDaemon.Status] {
        let ids = rows.filter { $0.provider == "codex" && !$0.messages.isEmpty }.compactMap(\.nativeID)
        guard !ids.isEmpty else { return [:] }
        let daemon = self.daemon
        let found = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: daemon.statuses(of: ids)) }
        }
        return Dictionary(uniqueKeysWithValues: found.map { ("codex-" + $0.key, $0.value) })
    }

    func blocked(_ session: NativeSession) -> Bool {
        guard let key = session.hostID else { return false }
        return store?.sessions.contains { $0.id == key && $0.status == .waiting } == true ||
            engine?.feedItems.contains { $0.sessionID == key && $0.state == .pending && $0.liveGateID != nil } == true ||
            engine?.attentionItems.contains { $0.primarySessionID == key && $0.isAwaitingMaster && !$0.isTentative } == true
    }

    func progress(_ session: NativeSession) -> String {
        session.progress(live: store?.sessions.first { $0.id == session.hostID }?.status)
    }

    typealias Delivery = (Result<String, Error>) -> Void
    private var receipts = [String: Delivery]()
    private var pendingHosts = Set<String>()

    /// Load a particular conversation without changing the window selection or guessing a sibling.
    func deliver(_ text: String, target: BackgroundReply, stillPending: @escaping () -> Bool,
                 receipt: @escaping Delivery) async throws {
        guard target.agent == .codex || target.agent == .claude else {
            throw NativeRunner.Failure.failed(T("未发送。请在原客户端核对会话或处理原生提问。", "Not sent. Check the session or answer it in its own app."))
        }
        guard scope == nil || scope == target.cwd else { throw NativeRunner.Failure.busy }
        guard !text.isEmpty, text.utf8.count <= 65_536 else { throw NativeRunner.Failure.failed(T("消息为空或过长。", "The message is empty or too long.")) }
        guard pendingHosts.insert(target.hostID).inserted else { throw NativeRunner.Failure.busy }
        defer { pendingHosts.remove(target.hostID) }
        var target = target
        if !target.viaT3, try await Task.detached(operation: { [t3, target] in try t3.binding(for: target) != nil }).value {
            // T3 ends idle sessions, and then its own record is all that says where one runs. It does not overrule
            // another app: a native UUID alone cannot authorize delivery under T3's thread permissions.
            guard target.host == nil else {
                throw NativeRunner.Failure.failed(T("会话关联了 T3 Code，无法确认当前宿主，请在原会话核对。", "This session is linked to T3 Code and its host is not confirmed. Check the session itself."))
            }
            target.viaT3 = true
        }
        var exact = try await target.resolve(in: history, sharing: sharing, aliases: aliases)
        target.cwd = exact.cwd
        if !target.viaT3 { exact.daemon = await daemonStatuses([exact])[target.hostID] }
        guard let file = exact.file, stillPending(), !blocked(exact),
              !sessions.contains(where: { $0.hostID == target.hostID && $0.busy }) else { throw NativeRunner.Failure.busy }
        if target.viaT3 {
            let label = try await Task.detached(priority: .userInitiated) { [t3, target, exact] in
                try t3.send(text, to: target, expected: file, growing: target.growing(exact))
            }.value
            receipt(.success(label))
            return
        }
        let id = exact.id
        // Reuse the same execution and conflict checks as an explicit native-window send.
        guard jobs[id] == nil else { throw NativeRunner.Failure.busy }
        sessions.removeAll { $0.id == id }
        sessions.append(exact)
        pendingHosts.remove(target.hostID)
        try send(provider: target.agent.rawValue, cwd: target.cwd, sessionID: id, prompt: text)
        receipts[id] = receipt
    }

    @discardableResult func send(provider: String, cwd: String, sessionID: String?, prompt: String) throws -> String {
        let body = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = URL(fileURLWithPath: nativePath(cwd))
        guard ["codex", "claude"].contains(provider), cwd.hasPrefix("/"), !body.isEmpty, body.utf8.count <= 65_536,
              (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
              scope == nil || scope == url.path else { throw NativeRunner.Failure.failed(T("请检查项目目录、Agent 和消息长度。", "Check the project folder, agent and message length.")) }
        let old = sessions.first { $0.id == sessionID }
        let internalRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".agent-pulse").path
        guard url.path != internalRoot, !url.path.hasPrefix(internalRoot + "/") else {
            throw NativeRunner.Failure.failed(T("请选择 Agent Pulse 内部目录之外的项目。", "Choose a project outside Agent Pulse’s own folder."))
        }
        if let sessionID {
            guard let old, old.provider == provider, old.cwd == url.path, let host = old.hostID, !pendingHosts.contains(host),
                  old.canReply || old.openTurn != nil, !old.busy, jobs[sessionID] == nil, !blocked(old) else { throw NativeRunner.Failure.busy }
        }
        // These replies may write files or run commands, so they pass the same check as window and card replies.
        if old?.daemon != nil, let reason = engine?.refusal(for: body) { throw NativeRunner.Failure.failed(reason) }
        let id = sessionID ?? "native-" + UUID().uuidString.lowercased()
        let now = Date()
        var session = old ?? NativeSession(id: id, provider: provider, cwd: url.path, title: String(body.prefix(100)), updatedAt: now)
        session.state = "正在连接"; session.canReply = false; session.busy = true; session.error = nil; session.acceptedAt = nil
        session.updatedAt = now; session.version = UUID()
        let token = session.version
        revisions[id] = token
        session.messages.append(.init(id: token.uuidString, role: "user", text: body, date: now))
        sessions.removeAll { $0.id == id }
        sessions.insert(session, at: 0)
        jobs[id] = Task { [self] in
            do {
                // A running turn keeps writing its transcript. The daemon checks the turn ID instead.
                var intact = true
                if let old, old.openTurn == nil { intact = await history.validate(old) }
                if let old, !intact || blocked(old) {
                    throw NativeRunner.Failure.failed(T("原会话已变化，未发送。请刷新后确认最新消息。", "The session has moved on, so nothing was sent. Refresh and check the latest message."))
                }
                try Task.checkCancellation()
                try await run(id: id, session: session, body: body, turn: old?.openTurn)
            } catch {
                fail(id: id, error: error, old: old)
                receipts.removeValue(forKey: id)?(.failure(error))
            }
            jobs[id] = nil
            revisions[id] = UUID()
            refresh()
        }
        return id
    }

    /// A single consumer preserves callback order even when completion races the first text chunk.
    private func run(id: String, session: NativeSession, body: String, turn: String?) async throws {
        let (stream, sink) = AsyncThrowingStream<NativeRunner.Event, Error>.makeStream()
        let daemon = self.daemon
        let task = Task {
            do {
                if session.daemon != nil, let native = session.nativeID {
                    try await NativeRunner.run(daemon: daemon, cwd: session.cwd, sessionID: native, prompt: body,
                                               expectedTurn: turn, expectedFile: session.file) { sink.yield($0) }
                } else {
                    try await NativeRunner.run(provider: session.provider, cwd: session.cwd, sessionID: session.nativeID,
                                               prompt: body, model: session.provider == "codex" ? model : nil,
                                               expectedFile: session.file) { sink.yield($0) }
                }
                sink.finish()
            } catch { sink.finish(throwing: error) }
        }
        // Cancellation requests interruption. Keep draining until the provider confirms its outcome.
        let consumer = Task {
            for try await event in stream { self.consume(event, id: id) }
        }
        try await withTaskCancellationHandler { try await consumer.value } onCancel: { task.cancel() }
    }

    private func consume(_ event: NativeRunner.Event, id: String) {
        guard let i = sessions.firstIndex(where: { $0.id == id }) else { return }
        var row = sessions[i]
        switch event {
        case .opened(let native):
            row.nativeID = native
            if id.hasPrefix("native-") {
                aliases[row.provider + "-" + native] = id
                do {
                    try FileManager.default.createDirectory(at: mappingURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                            attributes: [.posixPermissions: 0o700])
                    try JSONEncoder().encode(aliases).write(to: mappingURL, options: .atomic)
                } catch { row.error = T("会话映射未保存，重启后请按原生 ID 查找。", "The session link was not saved. After a restart, look it up by its ID.") }
            }
        case .accepted:
            row.state = "已接受"
            if row.daemon != nil { row.acceptedAt = row.messages.last?.date }
        case .delivered: row.state = "已送达"
        case .handedOver: row.state = NativeSession.working; row.busy = false; row.version = UUID()
        case .text(let text), .completed(let text):
            if row.messages.last?.role == "assistant" { row.messages[row.messages.count - 1].text = text }
            else { row.messages.append(.init(id: UUID().uuidString, role: "assistant", text: text, date: Date())) }
            if case .completed = event {
                row.state = "已完成"; row.busy = false; row.version = UUID()
            } else { row.state = "执行中" }
        }
        row.updatedAt = Date()
        sessions[i] = row
        switch event {
        case .delivered, .completed:
            receipts.removeValue(forKey: id)?(.success(row.daemon == nil ? "已送达原会话" : "已送达原会话 · 沿用原权限"))
        default: break
        }
        if case .opened = event, let host = row.hostID {
            // A scanner may have observed the new file before the CLI announced its ID.
            sessions.removeAll { $0.id != id && $0.hostID == host && !$0.busy }
        }
    }

    private func fail(id: String, error: Error, old: NativeSession?) {
        guard let i = sessions.firstIndex(where: { $0.id == id }) else { return }
        var row = sessions[i]
        row.busy = false; row.error = error.localizedDescription; row.version = UUID()
        switch error as? NativeRunner.Failure {
        case .busy: row.state = NativeSession.unsent
        case .stopped: row.state = "已停止"; row.error = nil
        case .unknown: row.state = "结果未知"
        default:
            row.state = "失败"
            if error is CancellationError { row.error = T("发送前已取消。", "Cancelled before sending.") }
        }
        if row.state == NativeSession.unsent || (row.state == "失败" && row.messages.last?.role == "user") {
            if let old { row.messages = old.messages; row.canReply = old.canReply }
        }
        sessions[i] = row
    }

    func stop(_ id: String) {
        guard let i = sessions.firstIndex(where: { $0.id == id && $0.busy }) else { return }
        sessions[i].state = "正在停止"
        jobs[id]?.cancel()
    }
    func shutdown() { for job in jobs.values { job.cancel() } }
}
