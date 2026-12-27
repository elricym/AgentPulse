import Foundation

/// Invokes locally installed & authenticated CLIs (`agy`, `claude`, `codex`) as Pulse.
/// Enforces `AGENT_PULSE_MASTER=1` + active PID registry so hooks and scanners never recurse on Brain calls.
final class LocalCLIBrain: @unchecked Sendable {
    struct HarnessTurnInput {
        let promptBody: String
        let workspaceDir: String
        let mcpScriptPath: String
        let socketPath: String
        let controlToken: String
        let model: String
        let existingSessionID: String?
        let hasPreviousTurn: Bool
        let timeout: TimeInterval
        var channel = Channel.events
        /// Works on a copy of the conversation that is dropped afterwards. The conversation itself does not change.
        var branches = false
    }

    /// Judging a session and talking to the user never share a conversation, a token or a set of tools.
    enum Channel: String { case events, chat }

    enum TurnFailure: Error, Equatable {
        /// The CLI no longer has this conversation, so nothing was sent.
        case lost
        case timedOut
        case failed(String)

        init(detail: String, timedOut: Bool = false) {
            let text = detail.lowercased()
            if text.contains("no conversation found") || text.contains("no rollout found") || text.contains("conversation") && text.contains("not found") { self = .lost }
            else { self = timedOut ? .timedOut : .failed(detail.isEmpty ? T("没有给出回答。", "No answer came back.") : detail) }
        }
    }

    static func toolEnvironment(channel: Channel, socket: String, token: String) -> [String: String] {
        ["AGENT_PULSE_CONTROL_TOKEN": token, "AGENT_PULSE_SOCKET": socket, "AGENT_PULSE_CHANNEL": channel.rawValue]
    }

    struct HarnessTurnOutput {
        let reply: String
        let sessionID: String?
        let usedBackend: MasterBrainBackend
        /// How much the model had to read. Only Codex reports it.
        var contextTokens: Int? = nil
    }

    struct ModelFetchResult: Sendable {
        let models: [MasterModelOption]
        let source: String
        let error: String?
    }

    private static let pidLock = NSLock()
    private static var activeBrainPIDs = Set<Int32>()

    static func isActiveBrainPID(_ pid: Int32) -> Bool {
        pidLock.lock()
        defer { pidLock.unlock() }
        return activeBrainPIDs.contains(pid)
    }

    static func registerPID(_ pid: Int32) {
        pidLock.lock()
        activeBrainPIDs.insert(pid)
        pidLock.unlock()
    }

    static func unregisterPID(_ pid: Int32) {
        pidLock.lock()
        activeBrainPIDs.remove(pid)
        pidLock.unlock()
    }

    private let homeDir = FileManager.default.homeDirectoryForCurrentUser
    private let codexServer = MasterCodex()

    private let processLock = NSLock()
    private var running: Process?

    /// Ends the turn that is running now, and with it the Codex server that Pulse keeps. The next turn starts it again.
    func stopTurn() {
        codexServer.stop()
        processLock.withLock { if running?.isRunning == true { running?.terminate() } }
    }

    // MARK: - CLI Discovery & Model Listing

    func detectAvailableBackends() -> [MasterBrainBackend] {
        var found: [MasterBrainBackend] = []
        if resolveExecutable(for: .agy) != nil { found.append(.agy) }
        if resolveExecutable(for: .claude) != nil { found.append(.claude) }
        if resolveExecutable(for: .codex) != nil { found.append(.codex) }
        return found
    }

    func resolveExecutable(for backend: MasterBrainBackend) -> String? {
        let name: String
        switch backend {
        case .agy:    name = "agy"
        case .claude: name = "claude"
        case .codex:  name = "codex"
        }

        let fm = FileManager.default
        var candidates: [String] = [
            homeDir.appendingPathComponent(".local/bin/\(name)").path,
            homeDir.appendingPathComponent(".bun/bin/\(name)").path,
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)"
        ]

        // Include active nvm node versions if present
        let nvmRoot = homeDir.appendingPathComponent(".nvm/versions/node", isDirectory: true)
        if let versions = try? fm.contentsOfDirectory(atPath: nvmRoot.path) {
            for ver in versions.sorted().reversed() {
                candidates.append(nvmRoot.appendingPathComponent("\(ver)/bin/\(name)").path)
            }
        }

        // Also check PATH
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") {
                candidates.append("\(dir)/\(name)")
            }
        }

        for candidate in candidates {
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    func resolveActiveHarnessBackend(preferred: MasterBrainBackend) -> MasterBrainBackend? {
        resolveExecutable(for: preferred) != nil ? preferred : nil
    }

    /// Fetches the real available model list for the given backend without inventing fallback models.
    func fetchAvailableModels(for backend: MasterBrainBackend) -> ModelFetchResult {
        switch backend {
        case .agy:
            guard let exe = resolveExecutable(for: .agy) else {
                return ModelFetchResult(models: [], source: "agy models", error: "未检测到 agy 可执行文件")
            }
            let res = runIsolatedProcess(
                executable: exe,
                arguments: ["models"],
                timeout: 15.0,
                workingDirectory: "/tmp",
                role: "model-list"
            )
            if res.timedOut {
                return ModelFetchResult(models: [], source: "agy models", error: "拉取超时（15s）")
            }
            guard let raw = res.stdout else {
                return ModelFetchResult(models: [], source: "agy models", error: "执行 `agy models` 失败，请检查登录状态或查看日志")
            }
            var seen = Set<String>()
            var options: [MasterModelOption] = []
            for rawLine in raw.components(separatedBy: .newlines) {
                // Strip any carriage-return spinner fragments if present
                let lastSegment = rawLine.components(separatedBy: "\r").last ?? rawLine
                let line = lastSegment.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty else { continue }
                let id: String
                let display: String
                if let tabIdx = line.firstIndex(of: "\t") {
                    id = String(line[..<tabIdx]).trimmingCharacters(in: .whitespaces)
                    display = String(line[line.index(after: tabIdx)...]).trimmingCharacters(in: .whitespaces)
                } else {
                    let parts = line.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
                    guard let first = parts.first else { continue }
                    id = String(first)
                    display = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : id
                }
                guard !id.isEmpty, !id.contains(" "), seen.insert(id).inserted else { continue }
                options.append(MasterModelOption(id: id, displayName: display.isEmpty ? id : display))
            }
            if options.isEmpty {
                return ModelFetchResult(models: [], source: "agy models", error: "`agy models` 返回为空")
            }
            return ModelFetchResult(models: options, source: "agy models", error: nil)

        case .codex:
            let codexDir = homeDir.appendingPathComponent(".codex", isDirectory: true)
            let configURL = codexDir.appendingPathComponent("config.toml")
            let configText = (try? String(contentsOf: configURL, encoding: .utf8)) ?? ""

            var catalogPath: String? = nil
            var configuredModel: String? = nil
            for rawLine in configText.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("#") || line.isEmpty { continue }
                if line.hasPrefix("model_catalog_json"), let val = parseTomlStringValue(line) {
                    catalogPath = (val as NSString).expandingTildeInPath
                } else if line.hasPrefix("model ") || line.hasPrefix("model="), let val = parseTomlStringValue(line) {
                    configuredModel = val
                }
            }

            let cachePath = codexDir.appendingPathComponent("models_cache.json").path
            let chosenPath: String
            let sourceLabel: String
            if let cat = catalogPath, FileManager.default.isReadableFile(atPath: cat) {
                chosenPath = cat
                sourceLabel = URL(fileURLWithPath: cat).lastPathComponent
            } else if FileManager.default.isReadableFile(atPath: cachePath) {
                chosenPath = cachePath
                sourceLabel = "models_cache.json"
            } else {
                var fallbackOnly: [MasterModelOption] = []
                if let m = configuredModel, !m.isEmpty {
                    fallbackOnly.append(MasterModelOption(id: m, displayName: "\(m) (config.toml)"))
                }
                return ModelFetchResult(
                    models: fallbackOnly,
                    source: "~/.codex/config.toml",
                    error: fallbackOnly.isEmpty ? "未找到 ~/.codex/models_cache.json，请先运行一次 codex 或手动填写模型 ID" : nil
                )
            }

            var seen = Set<String>()
            var options: [MasterModelOption] = []
            if let data = try? Data(contentsOf: URL(fileURLWithPath: chosenPath)),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let rawModels = obj["models"] as? [[String: Any]] {
                for item in rawModels {
                    let vis = (item["visibility"] as? String)?.lowercased() ?? "list"
                    guard vis != "hide" else { continue }
                    guard let slug = (item["slug"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !slug.isEmpty,
                          seen.insert(slug).inserted else { continue }
                    let display = (item["display_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    options.append(MasterModelOption(id: slug, displayName: (display?.isEmpty == false) ? display! : slug))
                }
            }
            if let m = configuredModel, !m.isEmpty, seen.insert(m).inserted {
                options.insert(MasterModelOption(id: m, displayName: "\(m) (config.toml)"), at: 0)
            }
            if options.isEmpty {
                return ModelFetchResult(models: [], source: sourceLabel, error: "\(sourceLabel) 中没有可见模型")
            }
            return ModelFetchResult(models: options, source: "~/.codex/\(sourceLabel)", error: nil)

        case .claude:
            let settingsURL = homeDir
                .appendingPathComponent(".claude", isDirectory: true)
                .appendingPathComponent("settings.json")
            var seen = Set<String>()
            var options: [MasterModelOption] = []

            func appendModel(_ rawID: String?, label: String? = nil) {
                guard let id = rawID?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !id.isEmpty,
                      seen.insert(id).inserted else { return }
                options.append(MasterModelOption(id: id, displayName: label ?? id))
            }

            if let data = try? Data(contentsOf: settingsURL),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let env = obj["env"] as? [String: Any] ?? [:]
                if let smallFast = env["ANTHROPIC_SMALL_FAST_MODEL"] as? String {
                    appendModel(smallFast, label: "Small/Fast · \(smallFast)")
                }
                if let haiku = env["ANTHROPIC_DEFAULT_HAIKU_MODEL"] as? String {
                    appendModel(haiku, label: "Haiku · \(haiku)")
                }
                if let sonnet = env["ANTHROPIC_DEFAULT_SONNET_MODEL"] as? String {
                    appendModel(sonnet, label: "Sonnet · \(sonnet)")
                }
                if let opus = env["ANTHROPIC_DEFAULT_OPUS_MODEL"] as? String {
                    appendModel(opus, label: "Opus · \(opus)")
                }
                if let current = obj["model"] as? String {
                    appendModel(current, label: "当前默认 · \(current)")
                }
                if let caps = env["CLAUDE_CODE_MODEL_CAPABILITIES"] as? String {
                    for entry in caps.split(separator: ";") {
                        let modelID = entry.split(separator: "=", maxSplits: 1).first.map(String.init)
                        appendModel(modelID)
                    }
                }
            }

            if resolveExecutable(for: .claude) != nil {
                appendModel("haiku", label: "haiku (CLI 别名)")
                appendModel("sonnet", label: "sonnet (CLI 别名)")
                appendModel("opus", label: "opus (CLI 别名)")
            }

            if options.isEmpty {
                return ModelFetchResult(models: [], source: "~/.claude/settings.json", error: "未检测到 claude CLI 或模型配置")
            }
            return ModelFetchResult(models: options, source: "~/.claude/settings.json", error: nil)
        }
    }

    private func parseTomlStringValue(_ line: String) -> String? {
        guard let eq = line.firstIndex(of: "=") else { return nil }
        var rhs = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        if let commentIdx = rhs.firstIndex(of: "#") {
            rhs = String(rhs[..<commentIdx]).trimmingCharacters(in: .whitespaces)
        }
        if rhs.hasPrefix("\"") && rhs.hasSuffix("\"") && rhs.count >= 2 {
            return String(rhs.dropFirst().dropLast())
        }
        if rhs.hasPrefix("'") && rhs.hasSuffix("'") && rhs.count >= 2 {
            return String(rhs.dropFirst().dropLast())
        }
        return rhs.isEmpty ? nil : rhs
    }

    // MARK: - Unified Persistent Master Brain Channel

    func runPersistentMasterTurn(input: HarnessTurnInput, preferredBackend: MasterBrainBackend, executable: String? = nil) -> HarnessTurnOutput? {
        try? converse(input: input, preferredBackend: preferredBackend, executable: executable).get()
    }

    /// Writes into the conversation without asking for an answer. False when nothing was added.
    func updateConversation(_ input: HarnessTurnInput, shorten: Bool) -> Bool {
        guard let session = input.existingSessionID, let exe = resolveExecutable(for: .codex) else { return false }
        let began = ProcessInfo.processInfo.systemUptime
        do {
            try codexServer.update(session, adding: input.promptBody, shorten: shorten, executable: exe, input: input)
            AppLogger.shared.info("conversation updated in \(String(format: "%.1fs", ProcessInfo.processInfo.systemUptime - began))\(shorten ? ", shortened" : "")", category: "brain")
            return true
        } catch {
            AppLogger.shared.warn("conversation not updated: \(error.localizedDescription)", category: "brain")
            return false
        }
    }

    /// Runs one turn on exactly the chosen backend and model. It never falls back to another one and never retries.
    func converse(input: HarnessTurnInput, preferredBackend: MasterBrainBackend, executable: String? = nil) -> Result<HarnessTurnOutput, TurnFailure> {
        guard let exe = executable ?? resolveExecutable(for: preferredBackend) else {
            AppLogger.shared.warn("\(preferredBackend.rawValue) executable not found; skipping Master turn (no fallback)", category: "brain")
            return .failure(.failed(T("没有找到 \(preferredBackend.displayName)。", "\(preferredBackend.displayName) was not found.")))
        }
        let exactModel = input.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !exactModel.isEmpty else {
            AppLogger.shared.warn("No exact model configured for \(preferredBackend.rawValue); skipping Master turn (no fallback)", category: "brain")
            return .failure(.failed(T("没有选择模型。", "No model is chosen.")))
        }
        return invokePersistentHarness(backend: preferredBackend, executable: exe, exactModel: exactModel, prompt: input.promptBody,
                                       input: input, resumeSessionID: input.existingSessionID)
    }

    private func invokePersistentHarness(
        backend: MasterBrainBackend,
        executable: String,
        exactModel: String,
        prompt: String,
        input: HarnessTurnInput,
        resumeSessionID: String?
    ) -> Result<HarnessTurnOutput, TurnFailure> {
        let timeout = max(8.0, input.timeout)
        let toolEnvironment = Self.toolEnvironment(channel: input.channel, socket: input.socketPath, token: input.controlToken)

        switch backend {
        case .claude:
            // Inline MCP config carries the ephemeral token strictly to the MCP server process (never touches disk).
            let mcpPayload: [String: Any] = [
                "mcpServers": [
                    "agent_pulse": [
                        "command": "/usr/bin/python3",
                        "args": [input.mcpScriptPath],
                        "env": toolEnvironment
                    ]
                ]
            ]
            guard let mcpData = try? JSONSerialization.data(withJSONObject: mcpPayload),
                  let mcpJSON = String(data: mcpData, encoding: .utf8) else {
                return .failure(.failed(""))
            }

            var args: [String] = []
            let targetSessionID: String
            if let existing = resumeSessionID, !existing.isEmpty {
                args += ["--resume", existing]
                if input.branches { args += ["--fork-session", "--no-session-persistence"] }
                targetSessionID = existing
            } else {
                let freshID = UUID().uuidString.lowercased()
                args += ["--session-id", freshID]
                targetSessionID = freshID
            }

            args += [
                "-p", prompt,
                "--model", exactModel,
                "--output-format", "json",
                "--strict-mcp-config",
                "--mcp-config", mcpJSON,
                "--tools", "",
                "--allowedTools", "mcp__agent_pulse__*"
            ]

            let res = runIsolatedProcess(
                executable: executable,
                arguments: args,
                timeout: timeout,
                workingDirectory: input.workspaceDir,
                role: "master-harness"
            )
            guard let raw = res.stdout else {
                return .failure(.init(detail: res.detail, timedOut: res.timedOut))
            }
            let parsed = parseHarnessJSONOutput(raw: raw, fallbackSessionID: targetSessionID)
            guard !parsed.reply.isEmpty else { return .failure(.init(detail: formatDiagnosticExcerpt(stderrData: Data(), stdoutData: Data(raw.utf8)))) }
            return .success(HarnessTurnOutput(reply: parsed.reply, sessionID: parsed.sessionID, usedBackend: .claude))

        case .agy:
            // AGY discovers the scoped workspace plugin inside `input.workspaceDir/.agents/plugins/agent-pulse-master/`.
            // Strict session-only `--settings` allow its MCP tools in headless `-p` mode and nothing else.
            let agySettings: [String: Any] = [
                "permissions": [
                    "allow": [
                        "mcp(*)"
                    ],
                    "deny": [
                        "command(*)",
                        "write_file(*)",
                        "execute_url(*)",
                        "download_url(*)",
                        "read_file(*)"
                    ]
                ]
            ]
            guard let settingsData = try? JSONSerialization.data(withJSONObject: agySettings),
                  let settingsJSON = String(data: settingsData, encoding: .utf8) else {
                return .failure(.failed(""))
            }

            var args: [String] = []
            if let existing = resumeSessionID, !existing.isEmpty {
                args += ["-r", existing]
            }
            let printTimeout = max(5, Int(floor(timeout)) - 3)
            args += [
                "-p", prompt,
                "--model", exactModel,
                "--disable-slash-commands",
                "--sandbox",
                "--settings", settingsJSON,
                "--output-format", "json",
                "--print-timeout", "\(printTimeout)s"
            ]

            let res = runIsolatedProcess(
                executable: executable,
                arguments: args,
                timeout: timeout,
                workingDirectory: input.workspaceDir,
                role: "master-harness"
            )
            guard let raw = res.stdout else {
                return .failure(.init(detail: res.detail, timedOut: res.timedOut))
            }
            let parsed = parseHarnessJSONOutput(raw: raw, fallbackSessionID: resumeSessionID)
            guard !parsed.reply.isEmpty else { return .failure(.init(detail: formatDiagnosticExcerpt(stderrData: Data(), stdoutData: Data(raw.utf8)))) }
            return .success(HarnessTurnOutput(reply: parsed.reply, sessionID: parsed.sessionID, usedBackend: .agy))

        case .codex:
            if let existing = resumeSessionID, !existing.isEmpty {
                let began = ProcessInfo.processInfo.systemUptime
                func seconds() -> String { String(format: "%.1fs", ProcessInfo.processInfo.systemUptime - began) }
                do {
                    let reply = try codexServer.reply(to: prompt, in: existing, executable: executable, input: input)
                    AppLogger.shared.info("codex answered in \(seconds())", category: "brain")
                    return .success(HarnessTurnOutput(reply: reply.text, sessionID: existing, usedBackend: .codex, contextTokens: reply.contextTokens))
                } catch {
                    AppLogger.shared.warn("codex gave no answer after \(seconds()): \(error.localizedDescription)", category: "brain")
                    return .failure(.init(detail: error.localizedDescription, timedOut: (error as? MasterCodex.Failure)?.timedOut == true))
                }
            }

            // Only the first turn of a conversation gets here. It runs in a strict read-only sandbox with inline -c MCP
            // config (token never touches disk) and explicit per-tool approval for the controlled agent_pulse MCP tools.
            let outFile = "/tmp/agentpulse-codex-last-\(UUID().uuidString).txt"
            defer { try? FileManager.default.removeItem(atPath: outFile) }

            let escapedScript = tomlEscaped(input.mcpScriptPath)
            var commonOpts: [String] = [
                "-m", exactModel,
                "--skip-git-repo-check",
                "--json",
                "-o", outFile,
                "-c", "approval_policy=\"never\"",
                "-c", "sandbox_mode=\"read-only\"",
                "-c", "mcp_servers.agent_pulse.command=\"/usr/bin/python3\"",
                "-c", "mcp_servers.agent_pulse.args=[\"\(escapedScript)\"]"
            ]
            for (name, value) in toolEnvironment { commonOpts += ["-c", "mcp_servers.agent_pulse.env.\(name)=\"\(tomlEscaped(value))\""] }
            for tool in MasterCodex.tools {
                commonOpts += ["-c", "mcp_servers.agent_pulse.tools.\(tool).approval_mode=\"approve\""]
            }

            for name in codexServer.userTools() { commonOpts += ["-c", "mcp_servers.\(name).enabled=false"] }
            let args = ["exec", "-s", "read-only"] + MasterCodex.limits + commonOpts + [prompt]

            let res = runIsolatedProcess(
                executable: executable,
                arguments: args,
                timeout: timeout,
                workingDirectory: input.workspaceDir,
                role: "master-harness",
                isLastLine: Self.endsCodexTurn
            )
            guard let raw = res.stdout else {
                return .failure(.init(detail: res.detail, timedOut: res.timedOut))
            }

            let parsed = parseCodexJSONLOutput(raw: raw, lastMessageFile: outFile, fallbackSessionID: nil)
            guard !parsed.reply.isEmpty else { return .failure(.init(detail: formatDiagnosticExcerpt(stderrData: Data(), stdoutData: Data(raw.utf8)))) }
            return .success(HarnessTurnOutput(reply: parsed.reply, sessionID: parsed.sessionID, usedBackend: .codex))
        }
    }

    private func tomlEscaped(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private func parseHarnessJSONOutput(raw: String, fallbackSessionID: String?) -> (reply: String, sessionID: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", fallbackSessionID) }

        if let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let sid = (obj["session_id"] as? String)
                ?? (obj["sessionId"] as? String)
                ?? (obj["conversation_id"] as? String)
                ?? (obj["conversationId"] as? String)
                ?? fallbackSessionID

            if (obj["is_error"] as? Bool) == true {
                let errMsg = (obj["result"] as? String) ?? (obj["error"] as? String) ?? (obj["message"] as? String) ?? "unknown"
                AppLogger.shared.warn("Harness JSON returned is_error=true: \(String(errMsg.prefix(220)))", category: "brain")
                return ("", sid)
            }
            if let status = (obj["status"] as? String)?.uppercased(),
               status != "SUCCESS" && status != "OK" {
                let errMsg = (obj["error"] as? String) ?? (obj["message"] as? String) ?? (obj["response"] as? String) ?? ""
                AppLogger.shared.warn("Harness JSON returned status=\(status) \(String(errMsg.prefix(200)))", category: "brain")
                return ("", sid)
            }

            for key in ["result", "response", "text", "output", "message"] {
                if let str = obj[key] as? String {
                    let clean = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty {
                        return (clean, sid)
                    }
                }
            }

            if obj["response"] != nil || obj["result"] != nil || obj["conversation_id"] != nil || obj["session_id"] != nil || obj["denied_actions"] != nil {
                return ("", sid)
            }
        }
        return (trimmed, fallbackSessionID)
    }

    private func parseCodexJSONLOutput(raw: String, lastMessageFile: String, fallbackSessionID: String?) -> (reply: String, sessionID: String?) {
        var sessionID = fallbackSessionID
        var lastAgentText: String? = nil
        var hasEvents = false

        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"),
                  let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            hasEvents = hasEvents || obj["type"] is String
            if let tid = (obj["thread_id"] as? String) ?? (obj["session_id"] as? String), !tid.isEmpty {
                sessionID = tid
            }
            if let item = obj["item"] as? [String: Any],
               let type = item["type"] as? String,
               type == "agent_message",
               let text = item["text"] as? String,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lastAgentText = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        if let fileText = try? String(contentsOfFile: lastMessageFile, encoding: .utf8) {
            let clean = fileText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                return (clean, sessionID)
            }
        }
        if let lastAgentText {
            return (lastAgentText, sessionID)
        }
        // Events without a message are no answer, and nobody should read them as one.
        return (hasEvents ? "" : raw.trimmingCharacters(in: .whitespacesAndNewlines), sessionID)
    }

    /// The event itself, and not a message or a tool result that mentions it.
    static func endsCodexTurn(_ line: Data) -> Bool {
        guard line.range(of: Data("turn.completed".utf8)) != nil else { return false }
        return (try? JSONSerialization.jsonObject(with: line) as? [String: Any])?["type"] as? String == "turn.completed"
    }

    /// `isLastLine` finds the end of the output of a tool that takes seconds to exit after it. The process is then ended here.
    private func runIsolatedProcess(
        executable: String,
        arguments: [String],
        timeout: TimeInterval,
        workingDirectory: String = "/tmp",
        role: String = "brain",
        isLastLine: (@Sendable (Data) -> Bool)? = nil
    ) -> (stdout: String?, timedOut: Bool, detail: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        // Build clean PATH including executable's dir (e.g. nvm node) + user tool dirs + CRITICAL loop guard env vars
        var env = ProcessInfo.processInfo.environment
        let exeDir = URL(fileURLWithPath: executable).deletingLastPathComponent().path
        let extraPaths = [
            exeDir,
            homeDir.appendingPathComponent(".local/bin").path,
            homeDir.appendingPathComponent(".bun/bin").path,
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin"
        ]
        let existingPath = env["PATH"] ?? ""
        env["PATH"] = (extraPaths + [existingPath]).filter { !$0.isEmpty }.joined(separator: ":")
        env["AGENT_PULSE_MASTER"] = "1"
        env["AGENT_PULSE_ROLE"] = role
        // Ensure control token is NEVER leaked into the LLM harness process environment
        env.removeValue(forKey: "AGENT_PULSE_CONTROL_TOKEN")
        // Avoid nested Claude Code session guard if AgentPulse was launched from inside a Claude Code terminal
        env.removeValue(forKey: "CLAUDECODE")
        env.removeValue(forKey: "CLAUDE_CODE_ENTRYPOINT")
        process.environment = env

        process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let doneSem = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            doneSem.signal()
        }

        let cliName = URL(fileURLWithPath: executable).lastPathComponent
        do {
            try process.run()
        } catch {
            AppLogger.shared.error("Failed to launch \(cliName) (role=\(role)): \(error.localizedDescription)", category: "brain")
            return (nil, false, error.localizedDescription)
        }

        let pid = process.processIdentifier
        Self.registerPID(pid)
        processLock.withLock { running = process }
        defer {
            Self.unregisterPID(pid)
            processLock.withLock { running = nil }
        }

        // Drain stdout & stderr concurrently so output > 64KB can never deadlock the child on a full pipe buffer
        let readGroup = DispatchGroup()
        var capturedStdout = Data()
        var capturedStderr = Data()
        let finished = DispatchSemaphore(value: 0)
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            var lineStart = 0
            while true {
                let chunk = stdoutPipe.fileHandleForReading.availableData
                guard !chunk.isEmpty else { break }
                capturedStdout.append(chunk)
                guard let isLastLine, let end = capturedStdout.lastIndex(of: 10), end >= lineStart else { continue }
                if capturedStdout[lineStart...end].split(separator: 10).contains(where: { isLastLine(Data($0)) }) {
                    finished.signal()
                    doneSem.signal()
                }
                lineStart = end + 1
            }
            readGroup.leave()
        }
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            capturedStderr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }

        let waitResult = doneSem.wait(timeout: .now() + timeout)
        if waitResult == .timedOut {
            process.terminate()
            _ = readGroup.wait(timeout: .now() + 0.5)
            let errDetail = formatDiagnosticExcerpt(stderrData: capturedStderr, stdoutData: capturedStdout)
            let suffix = errDetail.isEmpty ? "" : " detail=\(errDetail)"
            AppLogger.shared.warn("\(cliName) timed out after \(String(format: "%.1f", timeout))s (role=\(role), pid=\(pid))\(suffix)", category: "brain")
            return (nil, true, errDetail)
        }

        let answered = finished.wait(timeout: .now()) == .success
        if answered, process.isRunning { process.terminate() }
        _ = readGroup.wait(timeout: .now() + 2.0)
        guard answered || process.terminationStatus == 0 else {
            let errDetail = formatDiagnosticExcerpt(stderrData: capturedStderr, stdoutData: capturedStdout)
            let suffix = errDetail.isEmpty ? "" : " detail=\(errDetail)"
            AppLogger.shared.warn("\(cliName) exited with status \(process.terminationStatus) (role=\(role))\(suffix)", category: "brain")
            return (nil, false, errDetail)
        }
        return (String(data: capturedStdout, encoding: .utf8), false, "")
    }

    private func formatDiagnosticExcerpt(stderrData: Data, stdoutData: Data) -> String {
        let stderrText = String(data: stderrData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stdoutText = String(data: stdoutData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let raw = !stderrText.isEmpty ? stderrText : stdoutText
        guard !raw.isEmpty else { return "" }
        let singleLine = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " | ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return String(singleLine.prefix(280))
    }
}
