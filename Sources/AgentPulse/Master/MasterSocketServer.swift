import Darwin
import Foundation
import Security

/// Lightweight local Unix Domain Socket server (`~/.agent-pulse/master.sock`)
/// handling:
/// 1. Synchronous NDJSON hook decision requests from Claude / Codex / AGY hooks (unprivileged)
/// 2. Token-authenticated Master Control requests from the local stdio MCP server (`kind == "control"`)
final class MasterSocketServer: @unchecked Sendable {
    typealias RequestHandler = @Sendable (HookGateRequest) -> HookGateResponse
    /// The second value tells whether the request comes from the conversation with the user.
    typealias ControlHandler = @Sendable (MasterControlRequest, Bool) -> MasterControlResponse

    let socketPath: String
    /// Per-launch 256-bit ephemeral secret held in memory to isolate Master control from worker processes.
    let controlToken: String
    /// The same for the conversation with the user, which may do other things than a turn about a session.
    var chatToken: String { stateLock.withLock { currentChatToken } }
    private var currentChatToken: String
    private let handler: RequestHandler
    private let controlHandler: ControlHandler?
    private let acceptQueue = DispatchQueue(label: "com.agentpulse.master.socket.accept", qos: .userInitiated)
    private let clientQueue = DispatchQueue(label: "com.agentpulse.master.socket.client", qos: .userInitiated, attributes: .concurrent)

    private let stateLock = NSLock()
    private var serverFD: Int32 = -1
    private var isRunning: Bool = false

    init(
        socketPath: String? = nil,
        handler: @escaping RequestHandler,
        controlHandler: ControlHandler? = nil
    ) {
        if let socketPath {
            self.socketPath = socketPath
        } else {
            let dir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".agent-pulse", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.socketPath = dir.appendingPathComponent("master.sock").path
        }
        self.controlToken = Self.generateEphemeralToken()
        self.currentChatToken = Self.generateEphemeralToken()
        self.handler = handler
        self.controlHandler = controlHandler
    }

    /// Turns away every call that the conversation with the user has made so far, also one that is still on its way.
    func renewChatToken() {
        let token = Self.generateEphemeralToken()
        stateLock.withLock { currentChatToken = token }
    }

    func isFromChat(_ request: MasterControlRequest) -> Bool { Self.constantTimeEquals(request.token, chatToken) }

    private static func generateEphemeralToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return UUID().uuidString.replacingOccurrences(of: "-", with: "")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        guard aBytes.count == bBytes.count, !aBytes.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<aBytes.count {
            diff |= aBytes[i] ^ bBytes[i]
        }
        return diff == 0
    }

    deinit {
        stop()
    }

    var isListening: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isRunning && serverFD >= 0
    }

    @discardableResult
    func start() -> Bool {
        stateLock.lock()
        if isRunning {
            stateLock.unlock()
            return true
        }

        // Defense in depth: ensure SIGPIPE never terminates the process on peer disconnect
        Darwin.signal(SIGPIPE, SIG_IGN)

        // Remove any stale socket file left from previous run
        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            let err = errno
            stateLock.unlock()
            AppLogger.shared.error("socket() failed for \(socketPath): errno=\(err)", category: "socket")
            return false
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < maxPathLen else {
            close(fd)
            stateLock.unlock()
            return false
        }

        withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: maxPathLen) { buf in
                for i in 0..<pathBytes.count {
                    buf[i] = pathBytes[i]
                }
                buf[pathBytes.count] = 0
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            close(fd)
            stateLock.unlock()
            AppLogger.shared.error("bind() failed for \(socketPath): errno=\(err)", category: "socket")
            return false
        }

        // Owner-only permissions on the local IPC socket
        chmod(socketPath, 0o600)

        guard listen(fd, 32) == 0 else {
            let err = errno
            close(fd)
            unlink(socketPath)
            stateLock.unlock()
            AppLogger.shared.error("listen() failed for \(socketPath): errno=\(err)", category: "socket")
            return false
        }

        self.serverFD = fd
        self.isRunning = true
        stateLock.unlock()

        AppLogger.shared.info("MasterSocketServer listening on \(socketPath)", category: "socket")

        acceptQueue.async { [weak self] in
            self?.acceptLoop(fd: fd)
        }
        return true
    }

    func stop() {
        stateLock.lock()
        let fd = serverFD
        serverFD = -1
        isRunning = false
        stateLock.unlock()

        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        unlink(socketPath)
    }

    private func acceptLoop(fd: Int32) {
        while true {
            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    accept(fd, sockPtr, &clientLen)
                }
            }

            if clientFD < 0 {
                let err = errno
                if err == EINTR { continue }
                stateLock.lock()
                let running = isRunning
                stateLock.unlock()
                if !running { break }
                AppLogger.shared.warn("accept() failed: errno=\(err)", category: "socket")
                usleep(20_000)
                continue
            }

            clientQueue.async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }

        // Prevent SIGPIPE per-socket on macOS if the client disconnects before we write back
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        // Apply strict socket read/write timeouts so a slow client never pins a worker thread
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        // Read single NDJSON request (up to 128 KB)
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.count < 131_072 {
            let n = read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            buffer.append(contentsOf: chunk[0..<n])
            if buffer.contains(0x0A) { break } // newline
        }

        // If client closed cleanly (EOF) or timed out without sending any payload, do not write back
        guard !buffer.isEmpty, let lineData = trimNewline(buffer), !lineData.isEmpty else {
            return
        }

        // Route 1: Token-authenticated Master Control requests (strictly separated from hooks)
        if let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
           let kind = obj["kind"] as? String,
           kind == "control" {
            let ctrlResp: MasterControlResponse
            if let req = try? JSONDecoder().decode(MasterControlRequest.self, from: lineData) {
                let fromChat = isFromChat(req)
                if fromChat || Self.constantTimeEquals(req.token, controlToken) {
                    if let controlHandler {
                        ctrlResp = controlHandler(req, fromChat)
                    } else {
                        ctrlResp = MasterControlResponse(
                            ok: false,
                            status: "error",
                            message: MasterPrompts.Result.unavailable,
                            approvalId: nil,
                            payloadJSON: nil
                        )
                    }
                } else {
                    ctrlResp = MasterControlResponse(
                        ok: false,
                        status: "denied",
                        message: MasterPrompts.Result.unauthorized,
                        approvalId: nil,
                        payloadJSON: nil
                    )
                }
            } else {
                ctrlResp = MasterControlResponse(
                    ok: false,
                    status: "error",
                    message: MasterPrompts.Result.invalid("request"),
                    approvalId: nil,
                    payloadJSON: nil
                )
            }
            writeNDJSON(ctrlResp, to: fd)
            return
        }

        // Route 2: Standard unprivileged Hook Gate requests
        let response: HookGateResponse
        if let request = try? JSONDecoder().decode(HookGateRequest.self, from: lineData) {
            response = handler(request)
        } else {
            response = HookGateResponse(action: "noop", reason: nil, ruleSource: "invalid-request", shadowOnly: true)
        }
        writeNDJSON(response, to: fd)
    }

    private func writeNDJSON<T: Encodable>(_ value: T, to fd: Int32) {
        if var outData = try? JSONEncoder().encode(value) {
            outData.append(0x0A)
            outData.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var totalSent = 0
                while totalSent < outData.count {
                    let sent = write(fd, base.advanced(by: totalSent), outData.count - totalSent)
                    if sent < 0 {
                        let err = errno
                        if err == EINTR { continue }
                        if err == EPIPE || err == ECONNRESET {
                            AppLogger.shared.warn("Socket client disconnected before response write (errno=\(err))", category: "socket")
                        } else {
                            AppLogger.shared.warn("Socket write failed (errno=\(err))", category: "socket")
                        }
                        break
                    }
                    if sent == 0 { break }
                    totalSent += sent
                }
            }
        }
    }

    private func trimNewline(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        if let nl = data.firstIndex(of: 0x0A) {
            return data.subdata(in: 0..<nl)
        }
        return data
    }
}
