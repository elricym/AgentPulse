import Darwin
import Foundation
import OSLog

/// Lightweight thread-safe file + OSLog logger writing to `~/.agent-pulse/agent-pulse.log`.
/// Auto-rotates at ~2 MB (keeping 1 backup) so diagnostics stay available without unbounded disk growth.
final class AppLogger: @unchecked Sendable {
    static let shared = AppLogger()

    enum Level: String {
        case info  = "INFO"
        case warn  = "WARN"
        case error = "ERROR"
    }

    let logURL: URL
    private let backupURL: URL
    private let maxBytes: UInt64 = 2 * 1024 * 1024
    private let queue = DispatchQueue(label: "com.agentpulse.logger", qos: .utility)
    private let osLogger = Logger(subsystem: "local.demo.AgentPulse", category: "runtime")
    private let isoFormatter: ISO8601DateFormatter

    private init() {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".agent-pulse", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.logURL = dir.appendingPathComponent("agent-pulse.log")
        self.backupURL = dir.appendingPathComponent("agent-pulse.log.1")

        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        fmt.timeZone = .current
        self.isoFormatter = fmt
    }

    func installUncaughtExceptionHandler() {
        NSSetUncaughtExceptionHandler { exception in
            let stack = exception.callStackSymbols.prefix(20).joined(separator: "\n  ")
            AppLogger.shared.writeSync(
                level: .error,
                category: "exception",
                message: "Uncaught NSException \(exception.name.rawValue): \(exception.reason ?? "nil")\n  \(stack)"
            )
        }
    }

    func info(_ message: String, category: String = "app") {
        log(level: .info, category: category, message: message)
    }

    func warn(_ message: String, category: String = "app") {
        log(level: .warn, category: category, message: message)
    }

    func error(_ message: String, category: String = "app") {
        log(level: .error, category: category, message: message)
    }

    func flushSync() {
        queue.sync {}
    }

    private func log(level: Level, category: String, message: String) {
        switch level {
        case .info:
            osLogger.info("[\(category, privacy: .public)] \(message, privacy: .public)")
        case .warn:
            osLogger.warning("[\(category, privacy: .public)] \(message, privacy: .public)")
        case .error:
            osLogger.error("[\(category, privacy: .public)] \(message, privacy: .public)")
        }

        let stamp = Date()
        queue.async { [weak self] in
            self?.appendUnlocked(date: stamp, level: level, category: category, message: message)
        }
    }

    private func writeSync(level: Level, category: String, message: String) {
        let stamp = Date()
        queue.sync {
            appendUnlocked(date: stamp, level: level, category: category, message: message)
        }
    }

    private func appendUnlocked(date: Date, level: Level, category: String, message: String) {
        let fm = FileManager.default
        let dir = logURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        if let attrs = try? fm.attributesOfItem(atPath: logURL.path),
           let size = attrs[.size] as? UInt64,
           size >= maxBytes {
            try? fm.removeItem(at: backupURL)
            try? fm.moveItem(at: logURL, to: backupURL)
        }

        let ts = isoFormatter.string(from: date)
        let pid = ProcessInfo.processInfo.processIdentifier
        let line = "\(ts) [pid:\(pid)] [\(level.rawValue)] [\(category)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        if fm.fileExists(atPath: logURL.path),
           let handle = try? FileHandle(forWritingTo: logURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: logURL, options: .atomic)
        }
    }
}
