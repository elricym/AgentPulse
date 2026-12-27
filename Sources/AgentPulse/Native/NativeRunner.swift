import Darwin
import Foundation

/// One explicit request, one owned subprocess. No `--continue`, fork or retry on failure.
struct NativeRunner {
    enum Event: Sendable, Equatable {
        case opened(String)      // native session ID
        case accepted(String)    // provider acknowledgement, not task completion
        case delivered(String)   // observed user item in the intended session and turn
        case text(String)        // cumulative visible response for the current item
        case completed(String)   // final visible result, after releasing the child
        case handedOver          // delivered to a turn its own client runs; follow it in the transcript
    }

    enum Failure: LocalizedError, Equatable {
        case busy, stopped, unknown(String), failed(String)

        var errorDescription: String? {
            switch self {
            case .busy: return T("这条会话正在原窗口使用，消息没有发出。请等它完成，或直接在原窗口回复。", "This session is in use in its own window, so nothing was sent. Wait for it to finish, or reply there.")
            case .stopped: return T("已确认中断当前轮次。", "The current turn was stopped.")
            case let .unknown(reason): return T("\(reason)；结果未知，请先查看原会话，避免重复发送。", "\(reason). The result is not confirmed. Check the session before sending again.")
            case let .failed(reason): return reason
            }
        }
    }

    typealias Handler = @Sendable (Event) -> Void
    typealias JSON = [String: Any]

    static func validateSelection(_ expected: NativeFile?, nativeID: String, codex: Bool) throws {
        guard let expected else { return }
        let name = URL(fileURLWithPath: expected.path).lastPathComponent
        guard (codex ? name.hasSuffix("-\(nativeID).jsonl") : name == "\(nativeID).jsonl"),
              NativeFile(expected.path) == expected else {
            throw Failure.failed(T("原会话已变化，未发送。请刷新后确认最新消息。", "The session has moved on, so nothing was sent. Refresh and check the latest message."))
        }
    }

    static func run(provider: String, cwd: String, sessionID: String?, prompt: String,
                    model: String?, expectedFile: NativeFile? = nil, onEvent: @escaping Handler) async throws {
        guard ["claude", "codex"].contains(provider),
              let executable = LocalCLIBrain().resolveExecutable(for: provider == "claude" ? .claude : .codex) else {
            throw Failure.failed(T("找不到对应的 Codex 或 Claude CLI，请检查安装。", "The Codex or Claude CLI was not found. Check that it is installed."))
        }
        try await run(executable: executable, provider: provider, cwd: cwd, sessionID: sessionID,
                      prompt: prompt, model: model, expectedFile: expectedFile, onEvent: onEvent)
    }

    static func run(executable: String, provider: String, cwd: String, sessionID: String?, prompt: String,
                    model: String?, timeout: TimeInterval = 900, expectedFile: NativeFile? = nil, onEvent: @escaping Handler) async throws {
        guard ["codex", "claude"].contains(provider), cwd.hasPrefix("/"),
              sessionID.map({ UUID(uuidString: $0) != nil }) ?? true,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              prompt.utf8.count <= 65_536, model?.hasPrefix("-") != true else {
            throw Failure.failed(T("会话 ID、项目目录、模型或指令无效。", "The session ID, project folder, model or message is not valid."))
        }
        let directory = URL(fileURLWithPath: nativePath(cwd))
        let child = NativeChild(timeout: timeout)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // Process I/O is synchronous and isolated from the UI and Swift's cooperative pool.
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = Result {
                        defer { child.close() }
                        try child.checkBeforeSend()
                        let reply: String
                        if provider == "codex" {
                            reply = try codex(child, executable, directory, sessionID, prompt, model, expectedFile, onEvent)
                        } else {
                            reply = try claude(child, executable, directory, sessionID, prompt, model, expectedFile, onEvent)
                        }
                        return reply
                    }
                    switch result {
                    case let .success(reply):
                        onEvent(.completed(reply))
                        continuation.resume()
                    case let .failure(error):
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            child.cancel()
        }
    }
}

/// Owned by the worker queue. The cancel flag is the only cross-thread state.
final class NativeChild: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let lock = NSLock()
    private var cancelled = false
    private var deadline: TimeInterval
    private var buffer = Data()
    private var dispatched = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    var isRunning: Bool { process.isRunning }
    var pid: Int32 { process.processIdentifier }

    init(timeout: TimeInterval) { deadline = ProcessInfo.processInfo.systemUptime + timeout }
    /// A child that serves several turns gets a new deadline for each one.
    func allow(_ timeout: TimeInterval) { deadline = ProcessInfo.processInfo.systemUptime + timeout }
    func cancel() { lock.withLock { cancelled = true } }
    func checkBeforeSend() throws { if isCancelled { throw CancellationError() } }

    func start(_ executable: String, _ directory: URL, _ args: [String], codex: Bool, extra: [String: String] = [:]) throws {
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where (key.hasPrefix("CODEX_") && !["CODEX_HOME", "CODEX_API_KEY"].contains(key)) ||
            ["CLAUDECODE", "CLAUDE_CODE_SESSION_ID", "PULSE_RECEIVER", "AGENT_PULSE_MASTER"].contains(key) {
            env.removeValue(forKey: key)
        }
        if codex { env["CODEX_INTERNAL_ORIGINATOR_OVERRIDE"] = "AgentPulse" }
        env.merge(extra) { $1 }
        let binary = URL(fileURLWithPath: executable)
        env["PATH"] = [binary.deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin",
                       env["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
        process.executableURL = binary
        process.currentDirectoryURL = directory
        process.environment = env
        process.arguments = args
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let fd = input.fileHandleForWriting.fileDescriptor
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
    }

    func close() {
        try? input.fileHandleForWriting.close()
        defer { try? output.fileHandleForReading.close() }
        guard process.processIdentifier > 0 else { return }
        // Not `waitUntilExit`. It can miss the exit and never return, and then nothing could be sent any more.
        func hasEnded() -> Bool {
            for _ in 0..<50 {
                guard process.isRunning else { return true }
                usleep(20_000)
            }
            return !process.isRunning
        }
        if hasEnded() { return }
        process.terminate()
        if hasEnded() { return }
        kill(process.processIdentifier, SIGKILL)
        _ = hasEnded()
    }

    func closeInput() throws { try input.fileHandleForWriting.close() }

    func failure(_ message: String) -> NativeRunner.Failure {
        dispatched ? .unknown(message) : .failed(message)
    }

    func limitRemainingTime(_ seconds: TimeInterval) {
        deadline = min(deadline, ProcessInfo.processInfo.systemUptime + seconds)
    }

    private func wait(_ fd: Int32, _ events: Int16, tick: () throws -> Void) throws {
        var pollFD = pollfd(fd: fd, events: events, revents: 0)
        while true {
            if ProcessInfo.processInfo.systemUptime >= deadline { throw failure(T("原生会话超时", "The session timed out")) }
            try tick()
            let count = poll(&pollFD, 1, 100)
            if count > 0 { return }
            if count < 0 && errno != EINTR { throw failure(T("原生进程通信失败", "Lost contact with the session process")) }
        }
    }

    func write(_ payload: NativeRunner.JSON, submitting: Bool = false) throws {
        try writeBytes(JSONSerialization.data(withJSONObject: payload) + Data([10]), submitting: submitting)
    }

    func writeBytes(_ bytes: Data, submitting: Bool) throws {
        let fd = input.fileHandleForWriting.fileDescriptor
        if submitting { try checkBeforeSend(); dispatched = true }
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < bytes.count {
                try wait(fd, Int16(POLLOUT)) {
                    if self.isCancelled && submitting { throw self.failure(T("发送过程中已请求停止", "A stop was requested while sending")) }
                }
                let count = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count > 0 { offset += count }
                else if errno != EINTR && errno != EAGAIN { throw failure(T("原生进程已断开", "The session process disconnected")) }
            }
        }
    }

    func read(tick: () throws -> Void) throws -> NativeRunner.JSON {
        let fd = output.fileHandleForReading.fileDescriptor
        while true {
            try tick()
            if let newline = buffer.firstIndex(of: 10) {
                let record = buffer[..<newline]
                buffer.removeSubrange(...newline)
                if record.isEmpty { continue }
                guard let obj = try? JSONSerialization.jsonObject(with: record) as? NativeRunner.JSON else {
                    throw failure(T("无法解析原生进程返回的数据", "The session process returned data that could not be read"))
                }
                return obj
            }
            guard buffer.count <= 16 * 1_024 * 1_024 else { throw failure(T("原生进程单条消息过大", "A message from the session process is too large")) }
            try wait(fd, Int16(POLLIN), tick: tick)
            var bytes = [UInt8](repeating: 0, count: 32_768)
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw failure(T("原生进程未确认结果就已退出", "The session process ended without confirming")) }
            buffer.append(contentsOf: bytes.prefix(count))
        }
    }
}
