import Foundation

/// Keeps one Codex app server running for Pulse, so a turn ends when Codex has answered.
/// `codex exec` answers and then takes several more seconds to exit, and the next turn has to wait for it.
///
/// It only continues conversations. Codex labels a new one by the client that starts it, and one started here
/// would show up in the user's own Codex list, so `codex exec` still runs the first turn.
final class MasterCodex: @unchecked Sendable {
    typealias JSON = NativeRunner.JSON

    struct Failure: LocalizedError {
        let errorDescription: String?
        var timedOut = false
        init(_ reason: String) { errorDescription = reason }
    }

    /// Any change needs a new server: it reads the user's settings and sign-in once, when it starts.
    private struct Setup: Equatable {
        let executable: String, files: [NativeFile?]
        let workspace: String, script: String, socket: String, token: String
    }

    static let tools = ["find_sessions", "read_session", "get_pulse_state", "handle_session_event", "reply_session", "focus_session",
                        "update_policy", "update_workstream", "save_memory"]

    /// Pulse works through its own tools alone. It gets no shell, so it cannot open files or run anything.
    /// The effort is set here because the user's own setting is meant for writing code. Pulse mostly looks things up.
    static let limits = ["model_reasoning_effort=\"low\"", "features.shell_tool=false", "features.memories=false", "features.hooks=false", "features.apps=false",
                         "features.plugins=false", "features.multi_agent=false", "web_search=\"disabled\""].flatMap { ["-c", $0] }

    private let settings: [URL]
    private let idleLimit: TimeInterval
    /// Held for a whole turn. One server answers one turn at a time.
    private let turnLock = NSLock()
    private var setup: Setup?
    private var threadID: String?
    private var requestID = 0
    private var idleTimer: DispatchWorkItem?
    /// Guards `child` alone, so `stop` can end a turn that is still waiting.
    private let childLock = NSLock()
    private var child: NativeChild?

    init(environment: [String: String] = ProcessInfo.processInfo.environment, idleLimit: TimeInterval = 600) {
        let home = environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        settings = ["config.toml", "auth.json"].map(home.appendingPathComponent)
        self.idleLimit = idleLimit
    }

    deinit { close() }

    /// The MCP servers in the user's Codex settings, by the name to turn each one off with.
    func userTools() -> [String] {
        let text = (try? String(contentsOf: settings[0], encoding: .utf8)) ?? ""
        return text.matches(of: #/(?m)^\s*\[mcp_servers\.("[^"]+"|[^.\]\s]+)\]/#).map { String($0.1) }
    }

    /// Quitting closes the pipe, which ends the server. This also ends one in the middle of a turn.
    func stop() {
        guard let child = childLock.withLock({ child }) else { return }
        child.cancel()
        if child.isRunning { kill(child.pid, SIGTERM) }
    }

    struct Answer { let text: String, contextTokens: Int? }

    /// Continues `threadID` with one message, or a branch of it that is dropped afterwards, and returns Codex's final
    /// answer. Nothing is sent twice: after any failure the server is dropped, and the next turn starts a new one.
    func reply(to prompt: String, in threadID: String, executable: String, input: LocalCLIBrain.HarnessTurnInput) throws -> Answer {
        try use(executable, input) { child in
            guard input.branches else {
                if self.threadID != threadID { try open(threadID, child, input) }
                return try turn(prompt, threadID, child, input)
            }
            let branch = try open(threadID, child, input, branching: true)
            let answer = try turn(prompt, branch, child, input)
            _ = try call("thread/unsubscribe", ["threadId": branch], child)
            return answer
        }
    }

    /// Adds what Pulse should know without asking the model anything, then shortens the conversation if asked to.
    /// Throws only when the log is not in. A conversation that could not be shortened is tried again after the next answer.
    func update(_ threadID: String, adding log: String, shorten: Bool, executable: String, input: LocalCLIBrain.HarnessTurnInput) throws {
        var isIn = log.isEmpty
        do { try use(executable, input) { child in
            if self.threadID != threadID { try open(threadID, child, input) }
            if !log.isEmpty {
                // As Pulse's own words. Codex keeps every message of the user when it shortens, which would undo it.
                _ = try call("thread/inject_items", ["threadId": threadID, "items": [["type": "message", "role": "assistant", "content": [["type": "output_text", "text": log]]]]], child)
                isIn = true
            }
            guard shorten else { return }
            var early: [JSON] = []
            _ = try call("thread/compact/start", ["threadId": threadID], child) { early.append($0) }
            var queued = early.makeIterator()
            while true {
                let frame = try queued.next() ?? read(child)
                guard frame["method"] as? String == "turn/completed", let p = frame["params"] as? JSON, p["threadId"] as? String == threadID else { continue }
                guard (p["turn"] as? JSON)?["status"] as? String == "completed" else { throw Failure("Codex could not shorten the conversation") }
                return
            }
        } } catch {
            guard isIn else { throw error }
            AppLogger.shared.warn("conversation not shortened: \(error.localizedDescription)", category: "brain")
        }
    }

    private func use<T>(_ executable: String, _ input: LocalCLIBrain.HarnessTurnInput, _ work: (NativeChild) throws -> T) throws -> T {
        turnLock.lock()
        defer { turnLock.unlock() }
        idleTimer?.cancel()
        let deadline = ProcessInfo.processInfo.systemUptime + input.timeout
        do {
            let child = try server(executable, input)
            child.allow(deadline - ProcessInfo.processInfo.systemUptime)
            let result = try work(child)
            closeWhenIdle()
            return result
        } catch {
            close()
            guard ProcessInfo.processInfo.systemUptime >= deadline else { throw error }
            var late = Failure(error.localizedDescription)
            late.timedOut = true
            throw late
        }
    }

    // MARK: - The server

    private func server(_ executable: String, _ input: LocalCLIBrain.HarnessTurnInput) throws -> NativeChild {
        // Codex rewrites its sign-in when it renews it. Starting again then costs less than a second.
        let wanted = Setup(executable: executable, files: ([URL(fileURLWithPath: executable)] + settings).map { NativeFile($0.resolvingSymlinksInPath().path) },
                           workspace: input.workspaceDir, script: input.mcpScriptPath, socket: input.socketPath, token: input.controlToken)
        if let child, child.isRunning, setup == wanted { return child }
        close()
        let child = NativeChild(timeout: input.timeout)
        childLock.withLock { self.child = child }
        try child.start(executable, URL(fileURLWithPath: input.workspaceDir),
                        ["app-server", "--stdio", "-c", "thread_unload_delay_secs=0"] + Self.limits,
                        codex: true, extra: ["AGENT_PULSE_MASTER": "1", "AGENT_PULSE_ROLE": "master-harness"])
        LocalCLIBrain.registerPID(child.pid)
        setup = wanted
        _ = try call("initialize", ["clientInfo": ["name": "agentpulse", "title": "AgentPulse", "version": "1.0"]], child)
        try child.write(["method": "initialized", "params": JSON()])
        return child
    }

    private func close() {
        idleTimer?.cancel()
        threadID = nil
        setup = nil
        guard let child = childLock.withLock({ child }) else { return }
        child.close()
        LocalCLIBrain.unregisterPID(child.pid)
        childLock.withLock { self.child = nil }
    }

    /// The server holds over 100 MB and is back within a second, so it does not stay for a quiet afternoon.
    private func closeWhenIdle() {
        let timer = DispatchWorkItem { [weak self] in
            guard let self, self.turnLock.try() else { return }
            self.close()
            self.turnLock.unlock()
        }
        idleTimer = timer
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + idleLimit, execute: timer)
    }

    // MARK: - The conversation

    @discardableResult
    private func open(_ id: String, _ child: NativeChild, _ input: LocalCLIBrain.HarnessTurnInput, branching: Bool = false) throws -> String {
        if !branching, let old = threadID {
            threadID = nil
            _ = try call("thread/unsubscribe", ["threadId": old], child)
        }
        let config = try call("config/read", ["cwd": input.workspaceDir, "includeLayers": false], child)["config"] as? JSON
        // Pulse needs none of the user's own tools, and each would stay running beside the server.
        var servers: JSON = ((config?["mcp_servers"] as? JSON) ?? [:]).mapValues { _ in ["enabled": false] }
        servers["agent_pulse"] = [
            "command": "/usr/bin/python3", "args": [input.mcpScriptPath],
            "env": LocalCLIBrain.toolEnvironment(channel: input.channel, socket: input.socketPath, token: input.controlToken),
            "tools": Dictionary(uniqueKeysWithValues: Self.tools.map { ($0, ["approval_mode": "approve"]) })
        ] as JSON
        var params: JSON = [
            "threadId": id, "excludeTurns": true, "cwd": input.workspaceDir, "model": input.model,
            "approvalPolicy": "never", "sandbox": "read-only", "config": ["mcp_servers": servers]
        ]
        if branching { params["ephemeral"] = true }
        let opened = try call(branching ? "thread/fork" : "thread/resume", params, child)
        let thread = opened["thread"] as? JSON
        guard let opening = thread?["id"] as? String, branching ? opening != id && thread?["ephemeral"] as? Bool == true : opening == id,
              let sandbox = opened["sandbox"] as? JSON, sandbox["type"] as? String == "readOnly",
              sandbox["networkAccess"] as? Bool != true, opened["approvalPolicy"] as? String == "never" else {
            throw Failure("Codex did not confirm the conversation or read-only access")
        }
        if !branching { threadID = id }
        return opening
    }

    private func turn(_ prompt: String, _ thread: String, _ child: NativeChild, _ input: LocalCLIBrain.HarnessTurnInput) throws -> Answer {
        // The server may report on the turn before it confirms the turn's ID.
        var early: [JSON] = []
        let started = try call("turn/start", ["threadId": thread, "model": input.model, "input": [["type": "text", "text": prompt]]], child) { early.append($0) }
        guard let id = (started["turn"] as? JSON)?["id"] as? String else { throw Failure("Codex did not return a turn ID") }
        var answer = "", context: Int?
        var queued = early.makeIterator()
        while true {
            let frame = try queued.next() ?? read(child)
            guard let p = frame["params"] as? JSON, p["threadId"] as? String == thread else { continue }
            let turn = p["turn"] as? JSON
            // A turn that was cut off earlier may still report here.
            guard (p["turnId"] ?? turn?["id"]) as? String == id else { continue }
            switch frame["method"] as? String {
            case "thread/tokenUsage/updated":
                context = ((p["tokenUsage"] as? JSON)?["last"] as? JSON)?["inputTokens"] as? Int ?? context
            case "item/completed":
                if let item = p["item"] as? JSON, item["type"] as? String == "agentMessage", item["phase"] as? String != "commentary",
                   let text = item["text"] as? String { answer = text }
            case "turn/completed":
                guard turn?["status"] as? String == "completed" else {
                    throw Failure("Codex turn \(turn?["status"] as? String ?? "ended"): \((turn?["error"] as? JSON)?["message"] as? String ?? "no reason given")")
                }
                answer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !answer.isEmpty else { throw Failure("Codex gave no final answer") }
                return Answer(text: answer, contextTokens: context)
            default: break
            }
        }
    }

    // MARK: - Messages

    private func call(_ method: String, _ params: JSON, _ child: NativeChild, other: (JSON) -> Void = { _ in }) throws -> JSON {
        requestID += 1
        try child.write(["id": requestID, "method": method, "params": params])
        while true {
            let frame = try read(child)
            guard frame["id"] as? Int == requestID, frame["method"] == nil else { other(frame); continue }
            guard let result = frame["result"] as? JSON else {
                throw Failure("Codex \(method): \((frame["error"] as? JSON)?["message"] as? String ?? "unexpected response")")
            }
            return result
        }
    }

    private func read(_ child: NativeChild) throws -> JSON {
        while true {
            let frame = try child.read { try child.checkBeforeSend() }
            guard let id = frame["id"], frame["method"] != nil else { return frame }
            // Approvals and questions belong to the user, so Pulse's own session never gets one.
            try child.write(["id": id, "error": ["code": -32601, "message": "Unsupported request"]])
        }
    }
}
