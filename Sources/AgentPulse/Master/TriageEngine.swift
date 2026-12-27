import Foundation

/// Live Hook Gate Registry & Deterministic Safety Guardrails:
/// - Tracks active synchronous hook requests (`Stop`) waiting on `master.sock`
/// - Never blocks `PreToolUse` (e.g. `AskUserQuestion`) so native interactive prompts are never stalled or aborted
/// - Provides <2ms deterministic safety walls (catastrophic commands, high-risk external side effects, policy.md rules, loop caps)
/// - Supplies heuristic fallback decisions when no local CLI Brain is available or when a Master turn times out
final class TriageEngine: @unchecked Sendable {
    struct UserRule {
        enum Directive: String {
            case allow = "ALLOW"
            case ask   = "ASK"
            case deny  = "DENY"
        }
        let directive: Directive
        let pattern: String
    }

    struct LiveSessionEvent: Sendable {
        var hostApp: String? = nil
        let gateID: String
        let agent: AgentKind
        let eventKind: String // "stop" | "question" | "error"
        let sessionID: String
        let cwd: String?
        let projectName: String
        let userPrompt: String?
        let lastAssistantMessage: String?
        let questionJSON: String?
        let errorMessage: String?
        let transcriptPath: String?
        let terminationReason: String?
        let createdAt: Date
        let sourceExcerpt: String
        let holdsBlockingGate: Bool
    }

    struct FallbackDecision {
        let shouldAutoContinue: Bool
        let continuePrompt: String?
        let card: MasterDecisionCard?
    }

    private final class GateEntry {
        let id: String
        let sessionID: String
        let agent: AgentKind
        let eventKind: String
        let semaphore = DispatchSemaphore(value: 0)
        var response: HookGateResponse?
        var fulfilled = false

        init(id: String, sessionID: String, agent: AgentKind, eventKind: String) {
            self.id = id
            self.sessionID = sessionID
            self.agent = agent
            self.eventKind = eventKind
        }
    }

    static let silentHookGateTimeout: TimeInterval = 580.0
    static let visibleChatTriageTimeout: TimeInterval = 42.0

    private let database: MasterDatabase
    private let transcriptReader = TranscriptTailReader()

    private let stateLock = NSLock()
    private var autonomyLevel: MasterAutonomyLevel = .simpleTasks
    private var replyDeliveryMode: ReplyDeliveryMode = .visibleChat
    private var gates: [String: GateEntry] = [:]
    private var handledGateIDs = Set<String>()

    // Cached parsed user rules from policy.md
    private var cachedPolicyMtime: Date? = nil
    private var cachedUserRules: [UserRule] = []

    // Loop protection: prevent infinite Stop -> continue cycles on any session
    private var consecutiveContinues: [String: (count: Int, lastAt: Date)] = [:]

    var onLiveSessionEvent: (@Sendable (LiveSessionEvent) -> Void)?
    var onGateExpired: (@Sendable (String) -> Void)?

    init(database: MasterDatabase) {
        self.database = database
    }

    func updateAutonomyLevel(_ level: MasterAutonomyLevel) {
        stateLock.lock()
        autonomyLevel = level
        stateLock.unlock()
    }

    func currentAutonomyLevel() -> MasterAutonomyLevel {
        stateLock.lock()
        defer { stateLock.unlock() }
        return autonomyLevel
    }

    func updateReplyDeliveryMode(_ mode: ReplyDeliveryMode) {
        stateLock.lock()
        replyDeliveryMode = mode
        stateLock.unlock()
    }

    func currentReplyDeliveryMode() -> ReplyDeliveryMode {
        stateLock.lock()
        defer { stateLock.unlock() }
        return replyDeliveryMode
    }

    /// Decides whether a Stop hook should synchronously block waiting for a gate response.
    /// - `.silentHook` keeps the hook open (up to 580s) so human or Master replies can inject via Stop hook.
    /// - `.visibleChat` delivers human replies via tmux / UI paste, never via the Stop hook, so we only
    ///   hold a short triage gate (up to 42s) if Master is actually allowed to auto-continue this session.
    ///   At L0/L1 (or after hitting loop cap), auto-continue is impossible, so return immediately without blocking.
    func stopGatePolicy(forSessionID sessionID: String) -> (shouldHoldGate: Bool, waitTimeout: TimeInterval) {
        let mode = currentReplyDeliveryMode()
        switch mode {
        case .silentHook:
            return (true, Self.silentHookGateTimeout)
        case .visibleChat, .background:
            let level = currentAutonomyLevel()
            let canAutoContinue = level >= .simpleTasks && currentContinueCount(for: sessionID) < loopCap(for: level)
            if canAutoContinue {
                return (true, Self.visibleChatTriageTimeout)
            }
            return (false, 0)
        }
    }

    func invalidatePolicyCache() {
        stateLock.lock()
        cachedPolicyMtime = nil
        stateLock.unlock()
    }

    // MARK: - Live Gate Lifecycle

    func isGateLive(_ gateID: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let entry = gates[gateID] else { return false }
        return !entry.fulfilled
    }

    /// Returns an active live gate ID belonging to `sessionID`, if one is currently waiting.
    func activeLiveGateID(forSessionID sessionID: String) -> String? {
        guard !sessionID.isEmpty else { return nil }
        stateLock.lock()
        defer { stateLock.unlock() }
        return gates.values.first(where: { $0.sessionID == sessionID && !$0.fulfilled })?.id
    }

    func markGateHandled(_ gateID: String) {
        stateLock.lock()
        handledGateIDs.insert(gateID)
        stateLock.unlock()
    }

    func consumeHandledGateFlag(_ gateID: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return handledGateIDs.remove(gateID) != nil
    }

    @discardableResult
    func fulfillGate(_ gateID: String, response: HookGateResponse) -> Bool {
        stateLock.lock()
        guard let entry = gates.removeValue(forKey: gateID), !entry.fulfilled else {
            stateLock.unlock()
            return false
        }
        entry.response = response
        entry.fulfilled = true
        stateLock.unlock()

        entry.semaphore.signal()
        return true
    }

    func cancelAllGates() {
        stateLock.lock()
        let active = Array(gates.values)
        gates.removeAll()
        for entry in active where !entry.fulfilled {
            entry.response = HookGateResponse(action: "noop", reason: nil, ruleSource: "shutdown", shadowOnly: true)
            entry.fulfilled = true
        }
        stateLock.unlock()

        for entry in active {
            entry.semaphore.signal()
        }
    }

    @discardableResult
    private func expireGate(_ gateID: String) -> Bool {
        stateLock.lock()
        guard let entry = gates.removeValue(forKey: gateID), !entry.fulfilled else {
            stateLock.unlock()
            return false
        }
        entry.fulfilled = true
        stateLock.unlock()
        return true
    }

    // MARK: - Main Socket Gate Entrypoint (called synchronously on socket worker thread)

    /// Keeps short single-line excerpts compact (`label · text`), while putting a newline before
    /// multi-line or block-Markdown content so leading `#`, `- `, ```` ``` ````, `|`, `>` parse cleanly in peek cards.
    static func formatExcerpt(label: String, text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return label }
        let startsBlock = trimmed.hasPrefix("#")
            || trimmed.hasPrefix("- ")
            || trimmed.hasPrefix("* ")
            || trimmed.hasPrefix("+ ")
            || trimmed.hasPrefix(">")
            || trimmed.hasPrefix("```")
            || trimmed.hasPrefix("~~~")
            || trimmed.hasPrefix("|")
            || trimmed.range(of: #"^\d+[.)]\s"#, options: .regularExpression) != nil
        if startsBlock || trimmed.contains("\n") {
            return "\(label)\n\(trimmed)"
        }
        return "\(label) · \(trimmed)"
    }

    static func clipExcerpt(_ text: String, limit: Int = 2400) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit - 1)) + "…"
    }

    /// Keeps both the opening context and the closing lines (where questions/confirmations appear)
    /// when feeding long transcript replies into triage & Master.
    static func clipForAnalysis(_ text: String, headLimit: Int = 1200, tailLimit: Int = 1600) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > headLimit + tailLimit + 8 else { return trimmed }
        return String(trimmed.prefix(headLimit)) + "\n…\n" + String(trimmed.suffix(tailLimit))
    }

    func evaluate(request: HookGateRequest) -> HookGateResponse {
        let ev = request.event.lowercased()
        let toolLower = (request.tool ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isQuestionTool = (ev == "pretooluse" && (toolLower == "askuserquestion" || toolLower == "ask_question" || toolLower == "request_user_input"))
        let isStopEvent = (ev == "stop" || ev == "agent-turn-complete")

        // Never hold a synchronous gate on PreToolUse / question tools: blocking PreToolUse freezes
        // the host's native interactive prompt, and returning deny aborts the interaction.
        if isQuestionTool {
            return HookGateResponse(action: "noop", reason: nil, ruleSource: "non-blocking-question", shadowOnly: true)
        }

        guard isStopEvent else {
            return HookGateResponse(action: "noop", reason: nil, ruleSource: "ignored-event", shadowOnly: true)
        }

        let term = (request.terminationReason ?? "").uppercased()
        if term == "USER_CANCELED" {
            resetContinueCounter(for: request.sessionId)
            return HookGateResponse(action: "noop", reason: nil, ruleSource: "user-canceled", shadowOnly: true)
        }

        let agent = AgentKind(rawValue: request.agent.lowercased()) ?? .claude
        let projectName = request.projectName ?? request.cwd.map { URL(fileURLWithPath: $0).lastPathComponent } ?? agent.displayName
        let hasError = (term == "ERROR") || (request.error.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false)

        if !hasError && request.fullyIdle == false {
            return HookGateResponse(action: "noop", reason: nil, ruleSource: "not-fully-idle", shadowOnly: true)
        }

        let eventKind: String = hasError ? "error" : "stop"

        var source = "回复原文片段"
        var message = (request.lastAssistantMessage ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var displayExcerpt = request.replyExcerpt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTranscriptPath: String? = {
            if let path = request.transcriptPath, !path.isEmpty { return path }
            if agent == .codex,
               let threadID = SessionMetadataResolver.shared.extractCodexThreadID(
                   sessionID: request.sessionId,
                   transcriptPath: nil
               ) {
                return SessionMetadataResolver.shared.resolveCodexThread(threadID: threadID)?.rolloutPath
            }
            return nil
        }()
        if message.isEmpty, let path = resolvedTranscriptPath, !path.isEmpty {
            var latestReply = transcriptReader.readLatestAssistantMessage(path: path)
            if latestReply == nil && eventKind == "stop" {
                // Brief retry in case the host is flushing the final transcript line as Stop fires.
                Thread.sleep(forTimeInterval: 0.08)
                latestReply = transcriptReader.readLatestAssistantMessage(path: path)
            }
            if let latestReply {
                source = "回复原文片段"
                message = Self.clipForAnalysis(latestReply)
                if displayExcerpt == nil || displayExcerpt?.isEmpty == true {
                    displayExcerpt = Self.clipExcerpt(latestReply, limit: 2400)
                }
            } else if eventKind == "error",
                      let delta = transcriptReader.readDelta(path: path, previousOffset: 0) {
                source = "会话记录摘录"
                message = delta.excerpt.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        if eventKind == "stop" && message.isEmpty {
            resetContinueCounter(for: request.sessionId)
            return HookGateResponse(action: "noop", reason: nil, ruleSource: "stop-empty", shadowOnly: true)
        }

        let gateID = UUID().uuidString
        let policy = stopGatePolicy(forSessionID: request.sessionId)
        let effectiveReplyExcerpt: String? = {
            if let displayExcerpt, !displayExcerpt.isEmpty { return displayExcerpt }
            return message.isEmpty ? nil : message
        }()
        let sourceExcerpt = [
            (request.errorExcerpt ?? request.error).map { Self.formatExcerpt(label: "错误片段", text: $0) },
            effectiveReplyExcerpt.map { Self.formatExcerpt(label: source, text: $0) }
        ].compactMap { $0 }.joined(separator: "\n")

        let liveEvent = LiveSessionEvent(
            hostApp: request.hostApp,
            gateID: gateID,
            agent: agent,
            eventKind: eventKind,
            sessionID: request.sessionId,
            cwd: request.cwd,
            projectName: projectName,
            userPrompt: request.userPrompt ?? request.summary,
            lastAssistantMessage: message.isEmpty ? nil : message,
            questionJSON: request.questionJSON,
            errorMessage: request.error,
            transcriptPath: resolvedTranscriptPath,
            terminationReason: request.terminationReason,
            createdAt: Date(),
            sourceExcerpt: sourceExcerpt,
            holdsBlockingGate: policy.shouldHoldGate
        )

        guard policy.shouldHoldGate else {
            onLiveSessionEvent?(liveEvent)
            return HookGateResponse(action: "noop", reason: nil, ruleSource: "non-blocking-stop", shadowOnly: true)
        }

        let entry = GateEntry(id: gateID, sessionID: request.sessionId, agent: agent, eventKind: eventKind)
        stateLock.lock()
        gates[gateID] = entry
        stateLock.unlock()

        if let callback = onLiveSessionEvent {
            callback(liveEvent)
        } else {
            _ = fulfillGate(gateID, response: HookGateResponse(action: "noop", reason: nil, ruleSource: "no-listener", shadowOnly: true))
        }

        let waitResult = entry.semaphore.wait(timeout: .now() + policy.waitTimeout)
        if waitResult == .timedOut {
            if expireGate(gateID) {
                onGateExpired?(gateID)
            }
            return HookGateResponse(action: "noop", reason: nil, ruleSource: "gate-timeout", shadowOnly: true)
        }

        stateLock.lock()
        let resp = entry.response
        stateLock.unlock()
        return resp ?? HookGateResponse(action: "noop", reason: nil, ruleSource: "gate-empty", shadowOnly: true)
    }

    // MARK: - Deterministic Safety Floor & Level Enforcement

    func detectCatastrophic(_ text: String) -> String? {
        let lower = text.lowercased()
        let patterns = [
            "rm -rf /", "rm -rf /*", "rm -rf ~", "rm -rf $home",
            "mkfs.", "dd if=", ":(){:|:&};:", "chmod -r 777 /",
            "/.ssh", "~/.ssh", "/.aws", "~/.aws", "/.gnupg",
            "/.agent-pulse", "~/.agent-pulse", "master-mcp.py", "mcp_config.json"
        ]
        for p in patterns where lower.contains(p) {
            return T("触发 L0 物理安全红线 (\(p))", "Blocked by the L0 safety line (\(p))")
        }
        return nil
    }

    func detectHighRiskSideEffect(_ text: String) -> String? {
        let lower = text.lowercased()
        let risky = [
            "git push", "git reset --hard", "git clean -f", "rm -rf", "rm -r ",
            "sudo ", "curl ", "wget ", "| sh", "| bash",
            "npm publish", "cargo publish", "gh pr create", "gh issue",
            "kubectl delete", "kubectl apply", "terraform destroy", "terraform apply",
            "docker push", "brew uninstall", "killall ", "launchctl "
        ]
        for r in risky where lower.contains(r) {
            return T("涉及高风险或外部副作用 (\(r.trimmingCharacters(in: .whitespaces)))", "High risk or outside effects (\(r.trimmingCharacters(in: .whitespaces)))")
        }
        return nil
    }

    /// Computes the true minimum autonomy level required to auto-execute an option,
    /// combining Master's proposed `requiredLevel` with hard safety rails, policy.md rules, and loop caps.
    /// Returns >= 5 when human confirmation is mandatory (e.g., high-risk or loop cap reached),
    /// or >= 99 when blocked outright by catastrophic / DENY rule.
    func effectiveRequiredLevel(
        for option: MasterActionOption,
        eventKind: String,
        sessionID: String,
        currentLevel: MasterAutonomyLevel
    ) -> Int {
        let inspectionText = [
            option.label,
            option.replyText,
            option.taskTitle,
            option.targetCWD,
            option.policyPattern
        ]
        .compactMap { $0 }
        .joined(separator: " ")

        if detectCatastrophic(inspectionText) != nil {
            return 99
        }

        let lowerCombined = inspectionText.lowercased()
        var policyHint: UserRule.Directive? = nil
        for rule in loadUserRules() {
            if lowerCombined.contains(rule.pattern.lowercased()) {
                policyHint = rule.directive
                break
            }
        }
        if policyHint == .deny { return 99 }
        if policyHint == .ask { return 5 }

        if detectHighRiskSideEffect(inspectionText) != nil {
            return 5
        }

        // Focus / dismiss / policy updates are always explicit user controls (except explicit user turns)
        switch option.kind {
        case .focus, .dismiss, .updatePolicy:
            return 5
        case .dispatch:
            // Headless background worker dispatch is disabled; never auto-execute.
            return 99
        case .reply:
            let minByEvent = (eventKind == "question") ? 3 : 2
            var base = max(minByEvent, option.requiredLevel)
            if policyHint == .allow {
                base = min(base, 1)
            }
            if currentContinueCount(for: sessionID) >= loopCap(for: currentLevel) {
                return 5
            }
            return base
        }
    }

    func bumpContinueCounter(for sessionID: String) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let now = Date()
        if let entry = consecutiveContinues[sessionID], now.timeIntervalSince(entry.lastAt) <= 600 {
            consecutiveContinues[sessionID] = (entry.count + 1, now)
        } else {
            consecutiveContinues[sessionID] = (1, now)
        }
    }

    func resetContinueCounter(for sessionID: String) {
        stateLock.lock()
        consecutiveContinues.removeValue(forKey: sessionID)
        stateLock.unlock()
    }

    private func loopCap(for level: MasterAutonomyLevel) -> Int {
        switch level {
        case .advisor, .silentSafe: return 0
        case .simpleTasks:          return 2
        case .orchestrate:          return 4
        case .fullAuto:             return 6
        }
    }

    private func currentContinueCount(for sessionID: String) -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let entry = consecutiveContinues[sessionID] else { return 0 }
        if Date().timeIntervalSince(entry.lastAt) > 600 {
            consecutiveContinues.removeValue(forKey: sessionID)
            return 0
        }
        return entry.count
    }

    // MARK: - Deterministic Fallback (when no CLI Brain or Master turn timed out)

    /// The agent's own closing question, when it is short enough to stand as a title.
    static func lastQuestion(in text: String) -> String? {
        let plain = text.replacing(#/[*`_#>]/#, with: "")
        let match = plain.matches(of: #/[^。！!；;?？\r\n]*[?？]/#).last.map { String($0.0) } ?? ""
        let question = match.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacing(#/^(?:[-•]|\d+[.、)])\h*/#, with: "")
        return (4...48).contains(question.count) ? question : nil
    }

    /// A complete set of lettered choices belongs to the user, even at higher autonomy levels.
    func explicitChoiceCard(for event: LiveSessionEvent, workstreamID: String?) -> MasterDecisionCard? {
        guard event.eventKind == "stop", let raw = event.lastAssistantMessage,
              raw.contains("？") || raw.contains("?"), !raw.contains("~~~"), !raw.contains("```") else { return nil }
        let text = raw.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        let quoted = text.matches(of: #/(?:^|[^A-Za-z0-9_])(([A-Z])\h*[.、:：)）]?\h*(?:「[^「」\r\n]+」|“[^“”\r\n]+”|"[^"\r\n]+"))/#)
        var choices = quoted.map { (letter: String($0.2), text: String($0.1)) }
        if choices.isEmpty {
            for line in text.split(whereSeparator: \.isNewline) {
                if let match = line.wholeMatch(of: #/\h*(?:[-*]\h+)?(([A-Z])[.、:：)）]\h*\S.*)/#) {
                    choices.append((letter: String(match.2), text: String(match.1).trimmingCharacters(in: .whitespaces)))
                }
            }
        }
        let letters = choices.map(\.letter)
        guard letters == ["A", "B"] || letters == ["A", "B", "C"],
              choices.allSatisfy({ $0.text.count <= 63 && !$0.text.contains("？") && !$0.text.contains("?") }) else { return nil }
        // The agent's own words, shown and sent exactly as written.
        let options = choices.map { letter, text in
            MasterActionOption(id: "\(event.gateID)-\(letter)", label: text, kind: .reply,
                               requiredLevel: 5, replyText: text, targetAgent: event.agent,
                               targetCWD: event.cwd, targetSessionID: event.sessionID)
        }
        let now = Date()
        let gate = currentReplyDeliveryMode() == .silentHook && isGateLive(event.gateID) ? event.gateID : nil
        return MasterDecisionCard(id: UUID().uuidString, createdAt: now, updatedAt: now,
            eventCreatedAt: event.createdAt, sessionID: event.sessionID, workstreamID: workstreamID,
            agent: event.agent, projectName: event.projectName, eventKind: event.eventKind,
            headline: Self.lastQuestion(in: text) ?? T("\(event.agent.displayName) 请你选择", "\(event.agent.displayName) asks you to choose"), detail: raw, state: .pending, options: options,
            liveGateID: gate, hostApp: event.hostApp, cwd: event.cwd, sourceExcerpt: event.sourceExcerpt,
            transcriptPath: event.transcriptPath)
    }

    /// `dryRun` previews the decision without touching the continue counters, so it can be used
    /// to judge up front whether an event will need the user while the Master is still thinking.
    func fallbackHeuristicDecision(
        for event: LiveSessionEvent,
        workstreamID: String?,
        level: MasterAutonomyLevel,
        dryRun: Bool = false
    ) -> FallbackDecision {
        let now = Date()
        let pendingCardLiveGateID: String? = (currentReplyDeliveryMode() == .silentHook && isGateLive(event.gateID)) ? event.gateID : nil

        if event.eventKind == "error" {
            let errText = event.errorMessage ?? event.lastAssistantMessage ?? T("会话执行出错并中止", "The session stopped with an error")
            let cleanErr = String(errText.replacingOccurrences(of: "\n", with: " ").prefix(52))
            let options = [
                MasterActionOption(
                    id: UUID().uuidString,
                    label: T("排查报错原因，修复后重新验证", "Find the cause, fix it and check again"),
                    kind: .reply,
                    isRecommended: true,
                    requiredLevel: 4,
                    targetAgent: event.agent,
                    targetCWD: event.cwd,
                    targetSessionID: event.sessionID
                ),
                MasterActionOption(
                    id: UUID().uuidString,
                    label: T("去终端看", "Open the session"),
                    kind: .focus,
                    isRecommended: false,
                    requiredLevel: 0,
                    targetAgent: event.agent,
                    targetCWD: event.cwd,
                    targetSessionID: event.sessionID
                )
            ]
            let card = MasterDecisionCard(
                id: UUID().uuidString,
                createdAt: now,
                updatedAt: now,
                eventCreatedAt: event.createdAt,
                sessionID: event.sessionID,
                workstreamID: workstreamID,
                agent: event.agent,
                projectName: event.projectName,
                eventKind: "error",
                headline: T("\(event.agent.displayName) 出错：\(cleanErr)", "\(event.agent.displayName) error: \(cleanErr)"),
                detail: event.errorMessage,
                state: .pending,
                options: options,
                liveGateID: pendingCardLiveGateID,
                cwd: event.cwd,
                sourceExcerpt: event.sourceExcerpt.isEmpty ? nil : event.sourceExcerpt,
                transcriptPath: event.transcriptPath
            )
            return FallbackDecision(shouldAutoContinue: false, continuePrompt: nil, card: card)
        }

        if event.eventKind == "question" {
            let parsed = parseQuestionFallback(from: event.questionJSON)
            var options = parsed.options
            options.append(MasterActionOption(
                id: UUID().uuidString,
                label: T("去终端回答", "Answer in the session"),
                kind: .focus,
                isRecommended: options.isEmpty,
                requiredLevel: 0,
                targetAgent: event.agent,
                targetCWD: event.cwd,
                targetSessionID: event.sessionID
            ))
            let card = MasterDecisionCard(
                id: UUID().uuidString,
                createdAt: now,
                updatedAt: now,
                eventCreatedAt: event.createdAt,
                sessionID: event.sessionID,
                workstreamID: workstreamID,
                agent: event.agent,
                projectName: event.projectName,
                eventKind: "question",
                headline: parsed.headline,
                detail: parsed.detail,
                state: .pending,
                options: Array(options.prefix(3)),
                liveGateID: pendingCardLiveGateID,
                cwd: event.cwd,
                sourceExcerpt: event.sourceExcerpt.isEmpty ? nil : event.sourceExcerpt,
                transcriptPath: event.transcriptPath
            )
            return FallbackDecision(shouldAutoContinue: false, continuePrompt: nil, card: card)
        }

        // Stop event
        let tail = String((event.lastAssistantMessage ?? "").suffix(700))
        let tailLower = tail.lowercased()

        let routineQuestionMarkers = [
            "要不要我顺便跑", "要我运行测试吗", "需要我运行测试", "需要我跑一下测试",
            "需要我继续修复", "要我帮你跑", "是否运行测试", "要不要先跑",
            "would you like me to run", "should i run the test", "shall i run the tests",
            "want me to run", "do you want me to run", "should i proceed with running",
            "would you like me to fix", "should i go ahead and verify"
        ]

        if let marker = routineQuestionMarkers.first(where: { tailLower.contains($0) }) {
            let canAuto = level >= .simpleTasks && currentContinueCount(for: event.sessionID) < loopCap(for: level)
            if canAuto {
                if !dryRun { bumpContinueCounter(for: event.sessionID) }
                let card = MasterDecisionCard(
                    id: UUID().uuidString,
                    createdAt: now,
                    updatedAt: now,
                    sessionID: event.sessionID,
                    workstreamID: workstreamID,
                    agent: event.agent,
                    projectName: event.projectName,
                    eventKind: "stop",
                    headline: T("已回复 \(event.agent.displayName)：运行测试并验证", "Told \(event.agent.displayName) to run the tests"),
                    detail: String(tail.replacingOccurrences(of: "\n", with: " ").prefix(80)),
                    state: .autoHandled,
                    options: [],
                    canRevert: true,
                    cwd: event.cwd,
                    sourceExcerpt: event.sourceExcerpt.isEmpty ? nil : event.sourceExcerpt,
                    transcriptPath: event.transcriptPath
                )
                return FallbackDecision(shouldAutoContinue: true, continuePrompt: MasterPrompts.runTests, card: card)
            } else {
                let options = [
                    MasterActionOption(
                        id: UUID().uuidString,
                        label: T("运行相关测试和构建，修复错误后汇报", "Run the tests and build, fix errors, then report"),
                        kind: .reply,
                        isRecommended: true,
                        requiredLevel: 2,
                        targetAgent: event.agent,
                        targetCWD: event.cwd,
                        targetSessionID: event.sessionID,
                        rationale: T("会话末尾提到「\(marker)」", "The conversation ends with “\(marker)”")
                    ),
                    MasterActionOption(
                        id: UUID().uuidString,
                        label: T("本次不运行测试", "No tests this time"),
                        kind: .dismiss,
                        isRecommended: false,
                        requiredLevel: 0
                    )
                ]
                let card = MasterDecisionCard(
                    id: UUID().uuidString,
                    createdAt: now,
                    updatedAt: now,
                    eventCreatedAt: event.createdAt,
                    sessionID: event.sessionID,
                    workstreamID: workstreamID,
                    agent: event.agent,
                    projectName: event.projectName,
                    eventKind: "stop",
                    headline: T("\(event.agent.displayName) 询问是否运行测试验证", "\(event.agent.displayName) asks whether to run the tests"),
                    detail: String(tail.replacingOccurrences(of: "\n", with: " ").prefix(80)),
                    state: .pending,
                    options: options,
                    liveGateID: pendingCardLiveGateID,
                    cwd: event.cwd
                )
                return FallbackDecision(shouldAutoContinue: false, continuePrompt: nil, card: card)
            }
        }

        if tail.contains("?") || tail.contains("？") {
            let shortSummary = String(tail.replacingOccurrences(of: "\n", with: " ").suffix(68))
            let options = [
                MasterActionOption(
                    id: UUID().uuidString,
                    label: T("按你推荐的方案继续，完成后汇报", "Continue as you recommend, then report"),
                    kind: .reply,
                    isRecommended: true,
                    requiredLevel: 3,
                    targetAgent: event.agent,
                    targetCWD: event.cwd,
                    targetSessionID: event.sessionID,
                    rationale: T("会话正在提问，尚未确认是否给出了推荐方案", "It asks a question. Whether it recommends anything is not confirmed.")
                ),
                MasterActionOption(
                    id: UUID().uuidString,
                    label: T("去终端看", "Open the session"),
                    kind: .focus,
                    isRecommended: false,
                    requiredLevel: 0,
                    targetAgent: event.agent,
                    targetCWD: event.cwd,
                    targetSessionID: event.sessionID
                )
            ]
            let card = MasterDecisionCard(
                id: UUID().uuidString,
                createdAt: now,
                updatedAt: now,
                eventCreatedAt: event.createdAt,
                sessionID: event.sessionID,
                workstreamID: workstreamID,
                agent: event.agent,
                projectName: event.projectName,
                eventKind: "stop",
                headline: Self.lastQuestion(in: tail) ?? T("\(event.agent.displayName) 停下来向你确认", "\(event.agent.displayName) stopped to ask you"),
                detail: shortSummary,
                state: .pending,
                options: options,
                liveGateID: pendingCardLiveGateID,
                cwd: event.cwd,
                sourceExcerpt: event.sourceExcerpt.isEmpty ? nil : event.sourceExcerpt,
                transcriptPath: event.transcriptPath
            )
            return FallbackDecision(shouldAutoContinue: false, continuePrompt: nil, card: card)
        }

        if !dryRun { resetContinueCounter(for: event.sessionID) }
        return FallbackDecision(shouldAutoContinue: false, continuePrompt: nil, card: nil)
    }

    private func parseQuestionFallback(from questionJSON: String?) -> (headline: String, detail: String?, options: [MasterActionOption]) {
        guard let raw = questionJSON,
              let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let questions = obj["questions"] as? [[String: Any]],
              let firstQ = questions.first else {
            return (T("Agent 正在向你提问等待回答", "The agent is waiting for your answer"), nil, [])
        }
        let qText = (firstQ["question"] as? String ?? T("Agent 正在向你提问", "The agent has a question")).trimmingCharacters(in: .whitespacesAndNewlines)
        let headline = qText.count > 28 ? String(qText.prefix(27)) + "…" : qText
        var opts: [MasterActionOption] = []
        if let rawOpts = firstQ["options"] as? [[String: Any]] {
            for (idx, item) in rawOpts.prefix(2).enumerated() {
                if let label = item["label"] as? String, !label.isEmpty {
                    opts.append(MasterActionOption(
                        id: UUID().uuidString,
                        label: label,
                        kind: .reply,
                        isRecommended: idx == 0,
                        requiredLevel: 3,
                        replyText: label,
                        rationale: item["description"] as? String
                    ))
                }
            }
        }
        return (headline, qText.count > 28 ? qText : nil, opts)
    }

    // MARK: - Policy Rules Loader

    private func loadUserRules() -> [UserRule] {
        let fm = FileManager.default
        let attrs = try? fm.attributesOfItem(atPath: database.policyURL.path)
        let mtime = attrs?[.modificationDate] as? Date

        stateLock.lock()
        if let mtime, mtime == cachedPolicyMtime {
            let rules = cachedUserRules
            stateLock.unlock()
            return rules
        }
        stateLock.unlock()

        let text = database.readPolicyText()
        var parsed: [UserRule] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("- [ALLOW] ") {
                let pat = String(line.dropFirst("- [ALLOW] ".count)).trimmingCharacters(in: .whitespaces)
                if !pat.isEmpty { parsed.append(UserRule(directive: .allow, pattern: pat)) }
            } else if line.hasPrefix("- [ASK] ") {
                let pat = String(line.dropFirst("- [ASK] ".count)).trimmingCharacters(in: .whitespaces)
                if !pat.isEmpty { parsed.append(UserRule(directive: .ask, pattern: pat)) }
            } else if line.hasPrefix("- [DENY] ") {
                let pat = String(line.dropFirst("- [DENY] ".count)).trimmingCharacters(in: .whitespaces)
                if !pat.isEmpty { parsed.append(UserRule(directive: .deny, pattern: pat)) }
            }
        }

        stateLock.lock()
        cachedPolicyMtime = mtime
        cachedUserRules = parsed
        stateLock.unlock()
        return parsed
    }
}
