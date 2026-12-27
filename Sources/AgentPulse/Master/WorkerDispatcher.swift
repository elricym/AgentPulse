import Foundation

/// Dispatches and resumes real downstream worker tasks across locally installed `claude`, `codex`, and `agy` CLIs.
final class WorkerDispatcher: @unchecked Sendable {
    struct DispatchResult {
        let jobID: String
        let success: Bool
        let outputExcerpt: String
        let exitCode: Int32
    }

    private let brain = LocalCLIBrain()
    private let runQueue = DispatchQueue(label: "com.agentpulse.master.dispatcher", qos: .userInitiated, attributes: .concurrent)
    private let lock = NSLock()
    private var runningProcesses: [String: Process] = [:]

    func dispatch(
        jobID: String,
        agent: AgentKind,
        isResume: Bool,
        rawSessionID: String?,
        cwd: String,
        prompt: String,
        onStarted: @escaping @Sendable (Int32?) -> Void,
        onFinished: @escaping @Sendable (DispatchResult) -> Void
    ) {
        let backend: MasterBrainBackend
        switch agent {
        case .agy:    backend = .agy
        case .claude: backend = .claude
        case .codex:  backend = .codex
        }

        guard let executable = brain.resolveExecutable(for: backend) else {
            onFinished(DispatchResult(
                jobID: jobID,
                success: false,
                outputExcerpt: T("未找到 \(agent.displayName) CLI 可执行文件", "\(agent.displayName) CLI not found"),
                exitCode: 127
            ))
            return
        }

        let args = buildArguments(agent: agent, isResume: isResume, rawSessionID: rawSessionID, prompt: prompt)
        let workingDir = resolveValidDirectory(cwd)

        runQueue.async { [weak self] in
            guard let self else { return }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = args
            process.currentDirectoryURL = URL(fileURLWithPath: workingDir)

            // Intentionally do NOT set AGENT_PULSE_MASTER=1 so worker tasks are tracked cleanly as real sessions!
            var env = ProcessInfo.processInfo.environment
            let home = FileManager.default.homeDirectoryForCurrentUser
            let extraPaths = [
                home.appendingPathComponent(".local/bin").path,
                home.appendingPathComponent(".bun/bin").path,
                "/opt/homebrew/bin",
                "/usr/local/bin",
                "/usr/bin",
                "/bin"
            ]
            let existing = env["PATH"] ?? ""
            env["PATH"] = (extraPaths + [existing]).filter { !$0.isEmpty }.joined(separator: ":")
            env["AGENT_PULSE_DISPATCHED"] = "1"
            process.environment = env

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            do {
                try process.run()
            } catch {
                onFinished(DispatchResult(
                    jobID: jobID,
                    success: false,
                    outputExcerpt: T("启动失败：\(error.localizedDescription)", "Could not start: \(error.localizedDescription)"),
                    exitCode: -1
                ))
                return
            }

            let pid = process.processIdentifier
            self.lock.lock()
            self.runningProcesses[jobID] = process
            self.lock.unlock()

            onStarted(pid)

            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            self.lock.lock()
            self.runningProcesses.removeValue(forKey: jobID)
            self.lock.unlock()

            let exitCode = process.terminationStatus
            let outText = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let combined = outText.isEmpty ? errText : outText
            let cleanExcerpt = self.summarizeOutput(combined)

            onFinished(DispatchResult(
                jobID: jobID,
                success: exitCode == 0,
                outputExcerpt: cleanExcerpt.isEmpty ? (exitCode == 0 ? T("执行完成", "Done") : T("退出码 \(exitCode)", "Exit code \(exitCode)")) : cleanExcerpt,
                exitCode: exitCode
            ))
        }
    }

    func cancel(jobID: String) {
        lock.lock()
        let proc = runningProcesses.removeValue(forKey: jobID)
        lock.unlock()
        proc?.terminate()
    }

    func cancelAll() {
        lock.lock()
        let all = Array(runningProcesses.values)
        runningProcesses.removeAll()
        lock.unlock()
        for proc in all {
            proc.terminate()
        }
    }

    // MARK: - CLI Argument Builders

    private func buildArguments(agent: AgentKind, isResume: Bool, rawSessionID: String?, prompt: String) -> [String] {
        let usableID = Self.cleanSessionID(rawSessionID, agent: agent)

        switch agent {
        case .claude:
            if isResume {
                if let usableID {
                    return ["--resume", usableID, "-p", prompt]
                }
                return ["--continue", "-p", prompt]
            }
            return ["-p", prompt]

        case .codex:
            if isResume {
                if let usableID {
                    return ["exec", "resume", usableID, prompt]
                }
                return ["exec", "resume", "--last", prompt]
            }
            return ["exec", prompt]

        case .agy:
            if isResume {
                if let usableID {
                    return ["-r", usableID, "-p", prompt]
                }
                return ["-c", "-p", prompt]
            }
            return ["-p", prompt]
        }
    }

    /// Strips AgentPulse's `"claude-"` / `"codex-"` / `"agy-"` prefix; ignores synthetic `"proc-"` IDs.
    static func cleanSessionID(_ prefixedID: String?, agent: AgentKind) -> String? {
        guard var id = prefixedID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
            return nil
        }
        if id.hasPrefix("proc-") || id.hasPrefix("demo-") {
            return nil
        }
        let prefix = "\(agent.rawValue)-"
        if id.hasPrefix(prefix) {
            id = String(id.dropFirst(prefix.count))
        }
        // Heuristic: real UUID / session tokens are at least 8 chars without spaces
        guard id.count >= 8, !id.contains(" ") else { return nil }
        return id
    }

    private func resolveValidDirectory(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        if !expanded.isEmpty, FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
            return expanded
        }
        return FileManager.default.homeDirectoryForCurrentUser.path
    }

    private func summarizeOutput(_ text: String) -> String {
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let tail = lines.suffix(4).joined(separator: " ")
        if tail.count <= 220 {
            return tail
        }
        return String(tail.suffix(220))
    }
}
