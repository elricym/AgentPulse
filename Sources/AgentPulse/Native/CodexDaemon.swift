import Darwin
import Foundation

/// Codex terminal sessions live in one shared app-server that owns the thread and its writer lock.
/// AgentPulse joins as a second client and never subscribes to the thread: subscribers also receive
/// approval requests, and the first answer from any of them, even an error, settles the user's prompt.
struct CodexDaemon: Sendable {
    enum Status: Equatable, Sendable {
        case idle
        case active(turn: String)
        /// The turn stopped at an approval or question that belongs to the original client.
        case waiting
    }

    enum Receipt: Equatable, Sendable {
        case started
        /// The message was read by a turn that was already running.
        case joined
    }

    let socket: String
    /// Hooks may hold back a new turn's input for a while. A running turn reads it at its next step.
    var startTimeout: TimeInterval = 120
    var steerTimeout: TimeInterval = 900

    static var standard: CodexDaemon {
        let env = ProcessInfo.processInfo.environment
        let home = env["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        return CodexDaemon(socket: home.appendingPathComponent("app-server-control/app-server-control.sock").path)
    }

    /// Only threads loaded in the daemon are reported. `notLoaded` says nothing about other processes:
    /// a turn running in Codex Desktop looks the same from here.
    func statuses(of ids: [String]) -> [String: Status] {
        guard !ids.isEmpty, let link = try? CodexDaemonLink(socket, timeout: 2) else { return [:] }
        defer { link.close() }
        guard link.holds(anyOf: ids), (try? link.initialize()) != nil, let loaded = try? link.loaded() else { return [:] }
        var result = [String: Status]()
        for id in ids where loaded.contains(id) {
            if let status = try? link.status(id) { result[id] = status }
        }
        return result
    }

    /// `expectedTurn` is the running turn the user chose to add to. Without it the thread must be idle.
    /// Permissions are never passed: `turn/start` would apply them to all later turns of the user's session.
    func send(_ prompt: String, thread id: String, cwd: String, expectedTurn: String? = nil,
              expectedFile: NativeFile? = nil, isCancelled: @escaping () -> Bool = { false },
              onEvent: NativeRunner.Handler) throws -> Receipt {
        let gone = NativeRunner.Failure.failed(T("Codex 后台服务已断开或会话已关闭，消息没有发出。请重新发送。", "The Codex service disconnected or the session closed, so nothing was sent. Send it again."))
        let link: CodexDaemonLink
        do { link = try CodexDaemonLink(socket, timeout: 10) } catch { throw gone }
        defer { link.close() }
        guard link.holds(anyOf: [id]) else { throw gone }
        try link.initialize()
        guard let info = try link.call("thread/read", ["threadId": id, "includeTurns": false])["thread"] as? NativeRunner.JSON,
              info["id"] as? String == id, info["ephemeral"] as? Bool == false,
              let directory = info["cwd"] as? String, nativePath(directory) == cwd else {
            throw NativeRunner.Failure.failed(T("Codex 会话或项目目录不匹配，已停止发送。", "The Codex session or project folder does not match, so nothing was sent."))
        }
        guard let status = try link.status(id) else { throw gone }
        let changed = NativeRunner.Failure.failed(T("这一轮已经结束或变化，消息没有发出。请确认最新回复后再发送。", "This turn has ended or changed, so nothing was sent. Read the latest reply before sending."))
        switch status {
        case .waiting:
            throw NativeRunner.Failure.failed(T("会话正在等你确认，消息没有发出。请先到原窗口处理。", "The session is waiting for your approval, so nothing was sent. Answer it in its own window first."))
        case .active(let turn):
            guard let expectedTurn else { throw NativeRunner.Failure.busy }
            guard turn == expectedTurn else { throw changed }
        case .idle:
            guard expectedTurn == nil else { throw changed }
            try NativeRunner.validateSelection(expectedFile, nativeID: id, codex: true)
        }
        onEvent(.opened(id))
        if isCancelled() { throw CancellationError() }

        // The ID finds our message again. The server does not deduplicate by it, so never resend blindly.
        let messageID = "agentpulse-" + UUID().uuidString.lowercased()
        var params: NativeRunner.JSON = ["threadId": id, "clientUserMessageId": messageID,
                                         "input": [["type": "text", "text": prompt]]]
        let turn: String?
        if let expectedTurn {
            params["expectedTurnId"] = expectedTurn
            turn = try link.call("turn/steer", params, submitting: true)["turnId"] as? String
        } else {
            turn = (try link.call("turn/start", params, submitting: true)["turn"] as? NativeRunner.JSON)?["id"] as? String
        }
        let unknown = NativeRunner.Failure.unknown(T("Codex 已接受消息，但没有确认送达", "Codex accepted the message but did not confirm delivery"))
        guard let turn, !turn.isEmpty else { throw unknown }
        onEvent(.accepted(turn))

        // Acceptance only queues the input. An interrupted turn drops it without telling the sender.
        let deadline = ProcessInfo.processInfo.systemUptime + (expectedTurn == nil ? startTimeout : steerTimeout)
        var pause: UInt32 = 100_000
        while ProcessInfo.processInfo.systemUptime < deadline {
            link.extend(10)
            guard let rows = try link.call("thread/turns/list", ["threadId": id, "limit": 2, "itemsView": "full"])["data"]
                    as? [NativeRunner.JSON] else { throw unknown }
            for row in rows {
                let inputs = (row["items"] as? [NativeRunner.JSON] ?? []).filter { $0["type"] as? String == "userMessage" }
                guard let position = inputs.firstIndex(where: { $0["clientId"] as? String == messageID }) else { continue }
                onEvent(.delivered(row["id"] as? String ?? turn))
                // Another client can start a turn just before `turn/start`, which then joins it silently.
                return expectedTurn != nil || position > 0 ? .joined : .started
            }
            if let own = rows.first(where: { $0["id"] as? String == turn }), let state = own["status"] as? String,
               state != "inProgress" {
                throw NativeRunner.Failure.failed(T("这一轮在读到消息之前就结束了，消息没有送达。可以重新发送。", "This turn ended before reading the message, so it was not delivered. You can send it again."))
            }
            if isCancelled() { throw NativeRunner.Failure.unknown(T("已停止等待确认，消息可能仍会送达", "Stopped waiting. The message may still arrive")) }
            usleep(pause)
            pause = min(pause * 2, 2_000_000)
        }
        throw unknown
    }
}

/// A minimal WebSocket client over the daemon's Unix socket. Used by one worker at a time.
private final class CodexDaemonLink {
    private let fd: Int32
    private var deadline: TimeInterval
    private var buffer = [UInt8]()
    private var nextID = 0
    private var dispatched = false

    init(_ path: String, timeout: TimeInterval) throws {
        deadline = ProcessInfo.processInfo.systemUptime + timeout
        let real = Array(nativePath(path).utf8)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let unavailable = NativeRunner.Failure.failed(T("无法连接 Codex 后台服务", "Could not reach the Codex service"))
        guard real.count < MemoryLayout.size(ofValue: address.sun_path) else { throw unavailable }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: real) }
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw unavailable }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        var user = uid_t(), group = gid_t()
        // The path sits under /private/tmp. Never hand a prompt to another account's server.
        guard connected == 0, getpeereid(fd, &user, &group) == 0, user == getuid() else {
            Darwin.close(fd)
            throw unavailable
        }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        do { try handshake() } catch { Darwin.close(fd); throw error }
    }

    func close() { Darwin.close(fd) }
    func extend(_ seconds: TimeInterval) { deadline = ProcessInfo.processInfo.systemUptime + seconds }

    private func failure(_ message: String) -> NativeRunner.Failure {
        dispatched ? .unknown(message) : .failed(message)
    }

    /// The first client to initialize names every session the daemon creates afterwards, including the user's own.
    /// A held writer lock proves that another client came first, so check it before introducing ourselves.
    func holds(anyOf ids: [String]) -> Bool {
        var pid = pid_t()
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { return false }
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return false }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 16)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, Int32(files.count * stride))
        guard used > 0 else { return false }
        let locks = ids.map { "/thread-writer-locks/\($0).lock" }
        for file in files.prefix(Int(used) / stride) where file.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let length = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, length) == length else { continue }
            let path = withUnsafeBytes(of: &info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if locks.contains(where: path.hasSuffix) { return true }
        }
        return false
    }

    func initialize() throws {
        _ = try call("initialize", ["clientInfo": ["name": "agentpulse", "title": "AgentPulse", "version": "1.0"]])
        try write(["method": "initialized"])
    }

    func loaded() throws -> Set<String> {
        var ids = Set<String>()
        var cursor: String?
        repeat {
            let page = try call("thread/loaded/list", cursor.map { ["cursor": $0] } ?? [:])
            ids.formUnion(page["data"] as? [String] ?? [])
            cursor = page["nextCursor"] as? String
        } while cursor != nil
        return ids
    }

    /// Nil when the daemon does not hold the thread, or reports a state that is unsafe to send into.
    func status(_ id: String) throws -> CodexDaemon.Status? {
        let thread = try call("thread/read", ["threadId": id, "includeTurns": false])["thread"] as? NativeRunner.JSON
        guard let status = thread?["status"] as? NativeRunner.JSON else { return nil }
        switch status["type"] as? String {
        case "idle": return .idle
        case "active":
            guard (status["activeFlags"] as? [String] ?? []).isEmpty else { return .waiting }
            let rows = try call("thread/turns/list", ["threadId": id, "limit": 1])["data"] as? [NativeRunner.JSON]
            guard let turn = rows?.first, turn["status"] as? String == "inProgress",
                  let turnID = turn["id"] as? String else { return nil }
            return .active(turn: turnID)
        default: return nil
        }
    }

    func call(_ method: String, _ params: NativeRunner.JSON, submitting: Bool = false) throws -> NativeRunner.JSON {
        nextID += 1
        try write(["id": nextID, "method": method, "params": params], submitting: submitting)
        while true {
            let message = try readMessage()
            // Server requests carry a method too. Leave them unanswered for the original client.
            guard message["method"] == nil, message["id"] as? Int == nextID else { continue }
            if let error = message["error"] as? NativeRunner.JSON {
                let detail = error["message"] as? String ?? T("请求未通过", "The request was refused")
                if submitting, detail.contains("active turn") {
                    throw NativeRunner.Failure.failed(T("这一轮已经结束或变化，消息没有发出。请确认最新回复后再发送。", "This turn has ended or changed, so nothing was sent. Read the latest reply before sending."))
                }
                let text = "Codex \(method) · \(detail.prefix(240))"
                throw submitting ? NativeRunner.Failure.failed(text) : failure(text)
            }
            guard let result = message["result"] as? NativeRunner.JSON else { throw failure(T("Codex 响应格式不正确", "Codex sent an unexpected response")) }
            return result
        }
    }

    // MARK: Transport

    private func handshake() throws {
        let key = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        try send(Array(("GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
                        "Sec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\n\r\n").utf8))
        var head = [UInt8]()
        while !head.suffix(4).elementsEqual([13, 10, 13, 10]) {
            guard head.count < 16_384 else { throw failure(T("Codex 后台服务响应异常", "The Codex service sent an unexpected response")) }
            head += try take(1)
        }
        guard String(decoding: head, as: UTF8.self).hasPrefix("HTTP/1.1 101") else {
            throw failure(T("Codex 后台服务拒绝连接", "The Codex service refused the connection"))
        }
    }

    private func write(_ payload: NativeRunner.JSON, submitting: Bool = false) throws {
        let body = try JSONSerialization.data(withJSONObject: payload)
        if submitting { dispatched = true }
        try sendFrame(1, Array(body))
    }

    private func sendFrame(_ opcode: UInt8, _ body: [UInt8]) throws {
        var frame: [UInt8] = [0x80 | opcode]
        switch body.count {
        case ..<126: frame.append(0x80 | UInt8(body.count))
        case ..<65_536: frame += [0x80 | 126, UInt8(body.count >> 8), UInt8(body.count & 0xff)]
        default: frame.append(0x80 | 127); frame += (0..<8).reversed().map { UInt8((body.count >> ($0 * 8)) & 0xff) }
        }
        let mask = (0..<4).map { _ in UInt8.random(in: 0...255) }
        frame += mask
        frame += body.enumerated().map { $1 ^ mask[$0 & 3] }
        try send(frame)
    }

    private func readMessage() throws -> NativeRunner.JSON {
        var body = [UInt8]()
        while true {
            let head = try take(2)
            var length = Int(head[1] & 0x7f)
            if length == 126 { length = try take(2).reduce(0) { $0 << 8 | Int($1) } }
            else if length == 127 {
                let wide = try take(8)
                guard wide[0] == 0 else { throw failure(T("Codex 单条消息过大", "A message from Codex is too large")) }
                length = wide.reduce(0) { $0 << 8 | Int($1) }
            }
            guard head[1] & 0x80 == 0, length + body.count <= 64 * 1_024 * 1_024 else { throw failure(T("Codex 单条消息过大", "A message from Codex is too large")) }
            let payload = try take(length)
            switch head[0] & 0x0f {
            case 0, 1:
                body += payload
                guard head[0] & 0x80 != 0 else { continue }
                guard let message = try? JSONSerialization.jsonObject(with: Data(body)) as? NativeRunner.JSON else {
                    throw failure(T("无法解析 Codex 返回的数据", "Codex returned data that could not be read"))
                }
                return message
            case 9: try sendFrame(10, payload)
            case 10: continue
            default: throw failure(T("Codex 后台服务已断开", "The Codex service disconnected"))
            }
        }
    }

    private func wait(_ events: Int16) throws {
        var item = pollfd(fd: fd, events: events, revents: 0)
        while true {
            let left = deadline - ProcessInfo.processInfo.systemUptime
            guard left > 0 else { throw failure(T("Codex 后台服务响应超时", "The Codex service timed out")) }
            let count = poll(&item, 1, Int32(min(left * 1_000, 1_000)) + 1)
            if count > 0 { return }
            if count < 0 && errno != EINTR { throw failure(T("Codex 后台服务通信失败", "Lost contact with the Codex service")) }
        }
    }

    private func send(_ bytes: [UInt8]) throws {
        var offset = 0
        while offset < bytes.count {
            try wait(Int16(POLLOUT))
            let count = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + offset, bytes.count - offset) }
            if count > 0 { offset += count }
            else if errno != EINTR && errno != EAGAIN { throw failure(T("Codex 后台服务已断开", "The Codex service disconnected")) }
        }
    }

    private func take(_ count: Int) throws -> [UInt8] {
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while buffer.count < count {
            try wait(Int16(POLLIN))
            let got = Darwin.read(fd, &chunk, chunk.count)
            if got < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard got > 0 else { throw failure(T("Codex 后台服务已断开", "The Codex service disconnected")) }
            buffer += chunk.prefix(got)
        }
        defer { buffer.removeFirst(count) }
        return Array(buffer.prefix(count))
    }
}

extension NativeRunner {
    /// Hands one message to the thread's owner. The turn belongs to that client, so nothing here stops it.
    static func run(daemon: CodexDaemon, cwd: String, sessionID: String, prompt: String,
                    expectedTurn: String?, expectedFile: NativeFile?, onEvent: @escaping Handler) async throws {
        let cancelled = CancelFlag()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        _ = try daemon.send(prompt, thread: sessionID, cwd: cwd, expectedTurn: expectedTurn,
                                            expectedFile: expectedFile, isCancelled: { cancelled.value }, onEvent: onEvent)
                        onEvent(.handedOver)
                    })
                }
            }
        } onCancel: { cancelled.set() }
    }

    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        var value: Bool { lock.withLock { flag } }
        func set() { lock.withLock { flag = true } }
    }
}
