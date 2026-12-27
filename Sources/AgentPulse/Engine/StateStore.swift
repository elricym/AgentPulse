import AppKit
import Combine
import Foundation
import UserNotifications

@MainActor
final class StateStore: ObservableObject {
    @Published private(set) var sessions: [AgentSession] = []
    @Published var now: Date = Date()
    @Published var selectedFilter: AgentKind? = nil
    @Published var isDemoMode: Bool = false
    @Published var lastFocusMessage: String? = nil

    @Published var notificationsEnabled: Bool {
        didSet { UserDefaults.standard.set(notificationsEnabled, forKey: "agentpulse.notifications") }
    }
    @Published var soundEnabled: Bool {
        didSet { UserDefaults.standard.set(soundEnabled, forKey: "agentpulse.sound") }
    }

    /// While the island is on screen it owns alerting (peek + sound, timed and de-duplicated).
    /// System banners are only a fallback for when the island is hidden.
    var islandHandlesAlerts: Bool = false

    private var ingestor: EventIngestor!
    private let scanner = ProcessScanner()
    private let focuser = SessionFocuser()
    private let replySender = SessionReplySender()
    private let transcriptReader = TranscriptTailReader()
    private let codexRolloutProbe = CodexRolloutProbe()
    /// Last logged settlement per Codex record (`id` → `updatedAt|status`), so each one is logged once.
    private var loggedCodexSettlements: [String: String] = [:]
    private let scanQueue = DispatchQueue(label: "com.agentpulse.scanner", qos: .utility)

    private var hookPayloads: [HookSessionPayload] = []
    private var scanResult = ProcessScanner.ScanResult(sessions: [], alivePIDs: [])
    private var dismissedIDs: [String: Date] = [:]
    private var previousStatuses: [String: AgentStatus] = [:]

    private var tickTimer: Timer?
    private var scanTimer: Timer?
    private var demoTimer: Timer?
    private var demoStep: Int = 0
    private var canUseUserNotifications = false
    private var isScanInFlight = false

    init(startMonitoring: Bool = true) {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "agentpulse.notifications") == nil {
            defaults.set(true, forKey: "agentpulse.notifications")
        }
        if defaults.object(forKey: "agentpulse.sound") == nil {
            defaults.set(true, forKey: "agentpulse.sound")
        }
        self.notificationsEnabled = defaults.bool(forKey: "agentpulse.notifications")
        self.soundEnabled = defaults.bool(forKey: "agentpulse.sound")
        guard startMonitoring else { return }

        self.ingestor = EventIngestor { [weak self] in
            Task { @MainActor in
                self?.reloadHooks()
            }
        }

        setupNotificationsIfBundled()
        ingestor.startWatching()
        reloadHooks()
        triggerBackgroundScan()
        startTimers()
    }

    deinit {
        tickTimer?.invalidate()
        scanTimer?.invalidate()
        demoTimer?.invalidate()
    }

    // MARK: - Derived Metrics

    var filteredSessions: [AgentSession] {
        guard let filter = selectedFilter else { return sessions }
        return sessions.filter { $0.agent == filter }
    }

    var activeCount: Int {
        sessions.filter { $0.status.isActive }.count
    }

    var waitingCount: Int {
        sessions.filter { $0.status == .waiting }.count
    }

    var errorCount: Int {
        sessions.filter { $0.status == .error }.count
    }

    var doneCount: Int {
        sessions.filter { $0.status == .done }.count
    }

    var primarySession: AgentSession? {
        sessions.first
    }

    // MARK: - Actions

    /// Re-reads hook payloads and rescans processes. `completion` fires on the main actor once the
    /// fresh scan has been merged into `sessions`.
    func refreshNow(completion: (() -> Void)? = nil) {
        reloadHooks()
        triggerBackgroundScan(completion: completion)
    }

    /// Shows a short toast at the bottom of the command center.
    #if DEBUG
    func showSample(_ sample: [AgentSession]) { sessions = sample }
    #endif

    func flash(_ message: String) {
        publishFocusFeedback(message)
    }

    func dismiss(session: AgentSession) {
        dismissedIDs[session.id] = session.updatedAt
        if session.source == .hook {
            ingestor.removeSessionFile(for: session.id)
        }
        if isDemoMode {
            sessions.removeAll { $0.id == session.id }
        } else {
            reloadHooks()
        }
    }

    func clearFinished() {
        let finished = sessions.filter { $0.status == .done || $0.status == .idle || $0.status == .error }
        for s in finished {
            dismissedIDs[s.id] = s.updatedAt
        }
        let hookIDs = Set(finished.filter { $0.source == .hook }.map(\.id))
        ingestor.clearFinishedFiles(matching: hookIDs)
        if isDemoMode {
            sessions.removeAll { $0.status == .done || $0.status == .idle || $0.status == .error }
        } else {
            reloadHooks()
        }
    }

    func toggleDemoMode() {
        isDemoMode.toggle()
        if isDemoMode {
            demoStep = 0
            applyDemoSnapshot()
            demoTimer?.invalidate()
            demoTimer = Timer.scheduledTimer(withTimeInterval: 3.5, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.demoStep += 1
                    self?.applyDemoSnapshot()
                }
            }
        } else {
            demoTimer?.invalidate()
            demoTimer = nil
            reconcile()
        }
    }

    func openInFinder(path: String?) {
        guard let path, !path.isEmpty else { return }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
    }

    func copyPath(_ path: String?) {
        guard let path, !path.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    @discardableResult
    func focus(session: AgentSession) -> Bool {
        // If session lacks a live PID, see if our scanner found a live process for the same agent + cwd/repo
        var fallbackPID: Int32? = nil
        if session.pid == nil, let targetCWD = normalizePath(session.cwd) {
            fallbackPID = scanResult.sessions.first(where: {
                $0.agent == session.agent &&
                $0.pid != nil &&
                pathsOverlap(normalizePath($0.cwd), targetCWD)
            })?.pid
        }

        let result = focuser.focus(session: session, fallbackPID: fallbackPID)
        publishFocusFeedback(result.message)
        return result.success
    }

    @discardableResult
    func focus(workstream: Workstream, liveSessions: [AgentSession]) -> Bool {
        var fallbackPID: Int32? = liveSessions.compactMap(\.pid).first
        if fallbackPID == nil, let repo = normalizePath(workstream.repoPath) {
            let wsAgents = Set(workstream.agents)
            fallbackPID = scanResult.sessions.first(where: {
                $0.pid != nil &&
                (wsAgents.isEmpty || wsAgents.contains($0.agent)) &&
                pathsOverlap(normalizePath($0.cwd), repo)
            })?.pid
        }

        let result = focuser.focus(workstream: workstream, liveSessions: liveSessions, fallbackPID: fallbackPID)
        publishFocusFeedback(result.message)
        return result.success
    }

    func deliverVisibleReply(
        _ text: String,
        session: AgentSession?,
        agent: AgentKind,
        sessionID: String?,
        projectName: String,
        cwd: String?,
        transcriptPath: String?,
        hostApp: String?,
        hadLiveGate: Bool
    ) async -> ReplyDeliveryOutcome {
        let target: SessionFocuser.FocusTarget
        if let session {
            var fallbackPID: Int32? = nil
            if session.pid == nil, let targetCWD = normalizePath(session.cwd) {
                fallbackPID = scanResult.sessions.first(where: {
                    $0.agent == session.agent &&
                    $0.pid != nil &&
                    pathsOverlap(normalizePath($0.cwd), targetCWD)
                })?.pid
            }
            target = focuser.makeTarget(session: session, fallbackPID: fallbackPID)
        } else {
            var fallbackPID: Int32? = nil
            if let targetCWD = normalizePath(cwd) {
                fallbackPID = scanResult.sessions.first(where: {
                    $0.agent == agent &&
                    $0.pid != nil &&
                    pathsOverlap(normalizePath($0.cwd), targetCWD)
                })?.pid
            }
            target = SessionFocuser.FocusTarget(
                sessionID: sessionID,
                agent: agent,
                projectName: projectName,
                cwd: cwd,
                transcriptPath: transcriptPath,
                titleHints: [projectName],
                pid: fallbackPID,
                tty: nil,
                hostAppHint: hostApp,
                tmuxPane: nil
            )
        }
        return await replySender.deliver(
            text: text,
            target: target,
            focuser: focuser,
            hadLiveGate: hadLiveGate
        )
    }

    func answerAntigravityQuestion(
        optionText: String? = nil,
        customText: String? = nil,
        session: AgentSession?,
        sessionID: String?,
        projectName: String,
        cwd: String?,
        transcriptPath: String?,
        hostApp: String?
    ) async -> ReplyDeliveryOutcome {
        let target: SessionFocuser.FocusTarget
        if let session {
            target = focuser.makeTarget(session: session)
        } else {
            target = SessionFocuser.FocusTarget(
                sessionID: sessionID,
                agent: .agy,
                projectName: projectName,
                cwd: cwd,
                transcriptPath: transcriptPath,
                titleHints: [projectName],
                pid: nil,
                tty: nil,
                hostAppHint: hostApp ?? "Antigravity",
                tmuxPane: nil
            )
        }
        return await replySender.answerAntigravityQuestion(
            optionText: optionText,
            customText: customText,
            target: target,
            focuser: focuser
        )
    }

    private func publishFocusFeedback(_ message: String) {
        lastFocusMessage = message
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if self?.lastFocusMessage == message {
                self?.lastFocusMessage = nil
            }
        }
    }

    private func pathsOverlap(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let a = lhs, let b = rhs else { return false }
        return a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
    }

    // MARK: - Internal Engine

    private func startTimers() {
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.now = Date()
                if !self.isDemoMode {
                    self.reconcile()
                }
            }
        }

        scanTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.triggerBackgroundScan()
            }
        }
    }

    private func reloadHooks() {
        hookPayloads = ingestor.loadAllPayloads()
        if !isDemoMode {
            reconcile()
        }
    }

    private func triggerBackgroundScan(completion: (() -> Void)? = nil) {
        guard !isDemoMode else {
            completion?()
            return
        }
        if isScanInFlight && completion == nil {
            return
        }
        isScanInFlight = true
        let scanner = self.scanner
        scanQueue.async { [weak self] in
            let result = scanner.scan()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isScanInFlight = false
                self.scanResult = result
                if !self.isDemoMode {
                    self.reconcile()
                }
                completion?()
            }
        }
    }

    private func reconcile() {
        let currentNow = Date()
        var merged: [AgentSession] = []
        var coveredAgentCWDs = Set<String>()
        var coveredIDs = Set<String>()

        let codexSharedPIDs = CodexTurnSettlement.sharedHostPIDs(in: hookPayloads)

        // 1. Convert hook payloads (authoritative, millisecond-fresh)
        for payload in hookPayloads {
            guard let agent = AgentKind(rawValue: payload.agent.lowercased()) else { continue }
            var status = AgentStatus(rawValue: payload.status.lowercased()) ?? .thinking
            // Records written by older hook scripts mapped Claude's idle "waiting for your input"
            // reminder to `waiting`. That reminder means the turn is over, not that approval is needed.
            if status == .waiting,
               payload.event?.lowercased() == "notification",
               (payload.toolDetail ?? "").lowercased().contains("waiting for your input") {
                status = .done
            }
            let updatedAt = Date(timeIntervalSince1970: payload.updatedAt)
            let startedAt = payload.startedAt.map { Date(timeIntervalSince1970: $0) } ?? updatedAt
            let age = currentNow.timeIntervalSince(updatedAt)

            // Records written by older hook scripts mapped transient PostToolUse failures to `error`.
            if status == .error, payload.event?.lowercased() == "posttooluse" {
                status = age < 60 ? .thinking : .idle
            }

            // Hide stale completed/idle sessions older than 2 hours
            if (status == .done || status == .idle || status == .error) && age > 7200 {
                continue
            }

            // Dead-process protection: if CLI PID exited without Stop hook, clean up active state
            if let pid = payload.pid, pid > 0, !scanResult.alivePIDs.isEmpty {
                if !scanResult.alivePIDs.contains(pid) && (status.isActive || status == .waiting) {
                    status = age < 300 ? .done : .idle
                }
            }

            let resolvedTranscriptPath: String? = {
                if let p = payload.transcriptPath, !p.isEmpty { return p }
                if agent == .codex,
                   let threadID = SessionMetadataResolver.shared.extractCodexThreadID(
                       sessionID: payload.id,
                       transcriptPath: nil
                   ) {
                    return SessionMetadataResolver.shared.cachedCodexThread(threadID: threadID)?.rolloutPath
                }
                return nil
            }()

            // Codex turns whose Stop never arrived: `codex app-server` keeps one PID alive for every
            // IDE / desktop thread, so settle them from rollout evidence, then shared-PID quiet time.
            if agent == .codex {
                let before = status
                status = CodexTurnSettlement.settle(
                    payload: payload,
                    status: status,
                    transcriptPath: resolvedTranscriptPath,
                    sharedHostPIDs: codexSharedPIDs,
                    now: currentNow,
                    probe: codexRolloutProbe
                )
                let key = "\(payload.updatedAt)|\(status.rawValue)"
                if status != before, loggedCodexSettlements[payload.id] != key {
                    loggedCodexSettlements[payload.id] = key
                    AppLogger.shared.info(
                        "codex settled \(payload.id): \(before.rawValue) -> \(status.rawValue) (age \(Int(age))s)",
                        category: "state"
                    )
                }
            }

            // Timeout decay for sessions without a tracked PID (e.g. IDE sessions)
            if payload.pid == nil {
                if status.isActive && age > 240 {
                    status = .idle
                } else if status == .waiting && age > 1800 {
                    status = .idle
                }
            }

            let projectName: String
            if let explicit = payload.projectName, !explicit.isEmpty {
                projectName = explicit
            } else if let cwd = payload.cwd, !cwd.isEmpty {
                projectName = URL(fileURLWithPath: cwd).lastPathComponent
            } else {
                projectName = agent.displayName
            }

            let enrichedSummary = resolveDisplaySummary(
                agent: agent,
                sessionID: payload.id,
                transcriptPath: resolvedTranscriptPath,
                rawSummary: payload.summary
            )

            let liveActivity = status.isActive
                ? resolvedTranscriptPath.flatMap { transcriptReader.readLatestAssistantActivity(path: $0) }
                : nil

            let session = AgentSession(
                id: payload.id,
                agent: agent,
                status: status,
                source: .hook,
                cwd: payload.cwd,
                projectName: projectName,
                summary: enrichedSummary,
                currentTool: payload.tool,
                toolDetail: payload.toolDetail,
                questionExcerpt: payload.questionExcerpt,
                nativeQuestions: payload.nativeQuestions,
                modelName: payload.model,
                pid: payload.pid,
                startedAt: startedAt,
                updatedAt: updatedAt,
                lastEvent: payload.event,
                errorMessage: payload.error,
                transcriptPath: resolvedTranscriptPath,
                liveActivityText: liveActivity,
                tty: payload.tty,
                hostApp: payload.hostApp,
                tmuxPane: payload.tmuxPane
            )

            if let dismissedAt = dismissedIDs[session.id], session.updatedAt <= dismissedAt {
                continue
            }

            merged.append(session)
            coveredIDs.insert(session.id)
            if let cwd = normalizePath(session.cwd), age < 900 {
                coveredAgentCWDs.insert("\(agent.rawValue)|\(cwd)")
            }
        }

        // 2. Add read-only scanned sessions that aren't already represented by a hook
        for var scanned in scanResult.sessions {
            if coveredIDs.contains(scanned.id) { continue }
            if let cwd = normalizePath(scanned.cwd),
               coveredAgentCWDs.contains("\(scanned.agent.rawValue)|\(cwd)") {
                continue
            }
            if let dismissedAt = dismissedIDs[scanned.id], scanned.updatedAt <= dismissedAt {
                continue
            }
            if scanned.status.isActive, let path = scanned.transcriptPath {
                scanned.liveActivityText = transcriptReader.readLatestAssistantActivity(path: path)
            }
            merged.append(scanned)
        }

        // Probe sessions running in the system temp dir are noise everywhere (board, counts, alerts).
        merged.removeAll { ProjectNaming.isSystemTempPath($0.cwd) }

        // 3. Stable priority sort: waiting > active (thinking/tool) > error > done > idle
        // Tie-break by stable startedAt + id so running cards never leapfrog/jump around
        merged.sort { lhs, rhs in
            if lhs.status.sortRank != rhs.status.sortRank {
                return lhs.status.sortRank < rhs.status.sortRank
            }
            if lhs.status.isActive || lhs.status == .waiting {
                if lhs.startedAt != rhs.startedAt {
                    return lhs.startedAt < rhs.startedAt
                }
                return lhs.id < rhs.id
            }
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.id < rhs.id
        }

        // 4. Fire transition alerts before publishing
        detectTransitions(newSessions: merged)

        // 5. Avoid unnecessary SwiftUI / window re-layout churn when nothing changed
        if sessions != merged {
            let oldActive = sessions.filter { $0.status.isActive }.count
            let newActive = merged.filter { $0.status.isActive }.count
            if oldActive != newActive {
                AppLogger.shared.info("active sessions \(oldActive) -> \(newActive)", category: "state")
            }
            sessions = merged
        }
    }

    private func detectTransitions(newSessions: [AgentSession]) {
        let isInitialLoad = previousStatuses.isEmpty

        for session in newSessions {
            let old = previousStatuses[session.id]
            previousStatuses[session.id] = session.status

            guard !isInitialLoad, old != session.status, !islandHandlesAlerts else { continue }
            guard !isHostFrontmost(session.hostApp, agent: session.agent) else { continue }

            if session.status == .waiting {
                notifyUser(
                    title: T("\(session.agent.displayName) 需要你的确认", "\(session.agent.displayName) needs your answer"),
                    body: "\(session.projectName) · \(session.displaySubtitle)",
                    soundName: "Funk"
                )
            } else if session.status == .error {
                notifyUser(
                    title: T("\(session.agent.displayName) 执行出错", "\(session.agent.displayName) failed"),
                    body: "\(session.projectName) · \(session.displaySubtitle)",
                    soundName: "Basso"
                )
            }
        }
    }

    func isHostFrontmost(_ hostApp: String?, agent: AgentKind? = nil) -> Bool {
        focuser.isFrontmost(hostHint: hostApp, agent: agent)
    }

    /// Plays an alert sound if the user has sound enabled. Used by the island when it peeks.
    func playAlertSound(_ name: String?) {
        guard soundEnabled, let name else { return }
        NSSound(named: NSSound.Name(name))?.play()
    }

    private func setupNotificationsIfBundled() {
        // UNUserNotificationCenter requires a proper .app bundle identifier
        guard Bundle.main.bundleIdentifier != nil,
              Bundle.main.bundlePath.hasSuffix(".app") else {
            canUseUserNotifications = false
            return
        }
        canUseUserNotifications = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func notifyUser(title: String, body: String, soundName: String) {
        if soundEnabled {
            NSSound(named: NSSound.Name(soundName))?.play()
        }
        guard notificationsEnabled, canUseUserNotifications else { return }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private func normalizePath(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: false).standardized.path
    }

    private func resolveDisplaySummary(
        agent: AgentKind,
        sessionID: String,
        transcriptPath: String?,
        rawSummary: String?
    ) -> String? {
        let resolver = SessionMetadataResolver.shared
        switch agent {
        case .claude:
            if let uuid = resolver.extractClaudeSessionUUID(sessionID: sessionID, transcriptPath: transcriptPath),
               let title = resolver.cachedClaudeDesktopSession(cliSessionID: uuid)?.title,
               !title.isEmpty {
                return title
            }
            if let rawSummary, !rawSummary.hasPrefix("<system-reminder>") {
                return rawSummary
            }
            return nil
        case .agy:
            if let convID = resolver.extractAntigravityConversationID(sessionID: sessionID, transcriptPath: transcriptPath),
               let title = resolver.resolveAntigravityConversation(conversationID: convID)?.bestTitle,
               !title.isEmpty {
                return title
            }
            return rawSummary
        case .codex:
            if let threadID = resolver.extractCodexThreadID(sessionID: sessionID, transcriptPath: transcriptPath),
               let title = resolver.cachedCodexThread(threadID: threadID)?.bestTitle,
               !title.isEmpty {
                return title
            }
            return SessionMetadataResolver.cleanCodexUserPrompt(rawSummary) ?? rawSummary
        }
    }

    // MARK: - Live Demo Simulation

    private func applyDemoSnapshot() {
        let t = Date()
        let phase = demoStep % 4

        let claudeStatus: AgentStatus = (phase == 1 || phase == 2) ? .waiting : .tool
        let codexStatus: AgentStatus = (phase == 3) ? .done : .thinking
        let agyStatus: AgentStatus = (phase == 2) ? .tool : .thinking

        sessions = [
            AgentSession(
                id: "demo-claude",
                agent: .claude,
                status: claudeStatus,
                source: .demo,
                cwd: "/Users/demo/workspace/demo-apps/sample-lib",
                projectName: "sample-lib",
                summary: "Refactor virtual filesystem mount layer",
                currentTool: "Bash",
                toolDetail: claudeStatus == .waiting ? "Approve: rm -rf ./build-cache && cargo test" : "cargo test --workspace",
                modelName: "claude-opus-4-6",
                pid: 42101,
                startedAt: t.addingTimeInterval(-142),
                updatedAt: t,
                lastEvent: claudeStatus == .waiting ? "Notification" : "PreToolUse",
                errorMessage: nil
            ),
            AgentSession(
                id: "demo-agy",
                agent: .agy,
                status: agyStatus,
                source: .demo,
                cwd: "/Users/demo/workspace/demo-apps/agent-pulse",
                projectName: "agent-pulse",
                summary: "Build macOS menu bar cyber HUD",
                currentTool: agyStatus == .tool ? "run_command" : nil,
                toolDetail: agyStatus == .tool ? "swift build -c release" : nil,
                modelName: "gemini-4-neon",
                pid: nil,
                startedAt: t.addingTimeInterval(-68),
                updatedAt: t.addingTimeInterval(-1),
                lastEvent: agyStatus == .tool ? "PostToolUse" : "PreInvocation",
                errorMessage: nil
            ),
            AgentSession(
                id: "demo-codex",
                agent: .codex,
                status: codexStatus,
                source: .demo,
                cwd: "/Users/demo/workspace/demo-apps/sample-docs",
                projectName: "sample-docs",
                summary: "Add markdown full-text search index",
                currentTool: codexStatus == .done ? "apply_patch" : nil,
                toolDetail: nil,
                modelName: "gpt-5.4-codex",
                pid: 42889,
                startedAt: t.addingTimeInterval(-215),
                updatedAt: t.addingTimeInterval(-4),
                lastEvent: codexStatus == .done ? "Stop" : "UserPromptSubmit",
                errorMessage: nil
            )
        ].sorted { $0.status.sortRank < $1.status.sortRank }
    }
}
