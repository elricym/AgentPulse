import AppKit
import Combine
import Foundation

/// Central Master Agent coordinator:
/// - Judges sessions as they stop, and keeps one lasting conversation with the user (`PulseChat`)
/// - Handles live Stop / AskUserQuestion Hook gates with fast auto-execution or 1-click decision cards
/// - Folds live Claude/Codex/AGY sessions + Git truth into Project -> Workstream ledgers
@MainActor
final class WorkstreamEngine: ObservableObject {
    @Published private(set) var workstreams: [Workstream] = []
    /// Blocking alerts & direct decision cards surfaced on the Notch Island wings/peek.
    @Published private(set) var attentionItems: [MasterAttentionItem] = []
    @Published private(set) var activityLog: [MasterActivityEntry] = []
    /// Unified Master decision cards & daily timeline feed.
    @Published private(set) var feedItems: [MasterDecisionCard] = []
    @Published private(set) var activeHarnessBackend: MasterBrainBackend? = nil
    /// The lasting conversation with the user. Its changes are passed on, because the island shows them too.
    let chat: PulseChat
    private var chatCancellable: AnyCancellable?
    var isMasterReplying: Bool { chat.isReplying }
    @Published private(set) var isProcessingEvent: Bool = false
    @Published private(set) var dispatchedJobs: [DispatchedJob] = []
    @Published private(set) var socketOnline: Bool = false
    @Published private(set) var isSyncing: Bool = false
    @Published private(set) var detectedBackends: [MasterBrainBackend] = []
    @Published private(set) var configuredModels: [MasterBrainBackend: String] = [:]
    @Published private(set) var availableModelsByBackend: [MasterBrainBackend: [MasterModelOption]] = [:]
    @Published private(set) var modelFetchSourceByBackend: [MasterBrainBackend: String] = [:]
    @Published private(set) var modelFetchErrorByBackend: [MasterBrainBackend: String] = [:]
    @Published private(set) var fetchingModelBackends: Set<MasterBrainBackend> = []
    @Published private(set) var lastBrainNote: String? = nil

    private static let modelKeyPrefix = "agentpulse.master.model."

    @Published var brainBackend: MasterBrainBackend {
        didSet {
            UserDefaults.standard.set(brainBackend.rawValue, forKey: "agentpulse.master.backend")
            let resolved = brain.resolveActiveHarnessBackend(preferred: brainBackend)
            activeHarnessBackend = resolved
        }
    }

    func configuredModel(for backend: MasterBrainBackend) -> String {
        (configuredModels[backend] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var activeConfiguredModel: String {
        configuredModel(for: brainBackend)
    }

    func setConfiguredModel(_ rawModel: String, for backend: MasterBrainBackend) {
        let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let previous = configuredModel(for: backend)
        let key = Self.modelKeyPrefix + backend.rawValue
        if trimmed.isEmpty {
            configuredModels.removeValue(forKey: backend)
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            configuredModels[backend] = trimmed
            UserDefaults.standard.set(trimmed, forKey: key)
        }
        if previous != trimmed {
            // Reset persisted session for this backend so the newly chosen model starts cleanly
            savePersistedSessionID(nil, for: backend)
            savePersistedTurnCount(0, for: backend)
            if !trimmed.isEmpty {
                logActivity(workstreamID: nil, kind: "system", message: "设置 Master 模型：\(backend.shortLabel) → \(trimmed)")
                lastBrainNote = T("Master 模型：\(backend.shortLabel) · \(trimmed)", "Model: \(backend.shortLabel) · \(trimmed)")
            } else {
                logActivity(workstreamID: nil, kind: "system", message: "已清空 \(backend.shortLabel) 的模型配置")
            }
        }
    }

    func fetchAvailableModels(for backend: MasterBrainBackend) {
        #if DEBUG
        // A look check opens every settings page and must not call the user's own tools.
        if ProcessInfo.processInfo.environment["PULSE_LOOK_CHECK"] != nil { return }
        #endif
        guard !fetchingModelBackends.contains(backend) else { return }
        fetchingModelBackends.insert(backend)
        modelFetchErrorByBackend.removeValue(forKey: backend)

        let brainRef = self.brain
        bgQueue.async { [weak self] in
            let result = brainRef.fetchAvailableModels(for: backend)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.fetchingModelBackends.remove(backend)
                self.modelFetchSourceByBackend[backend] = result.source
                if let err = result.error, !err.isEmpty {
                    self.modelFetchErrorByBackend[backend] = err
                } else {
                    self.modelFetchErrorByBackend.removeValue(forKey: backend)
                }
                if !result.models.isEmpty || result.error == nil {
                    self.availableModelsByBackend[backend] = result.models
                }
            }
        }
    }

    @Published var autonomyLevel: MasterAutonomyLevel {
        didSet {
            UserDefaults.standard.set(autonomyLevel.rawValue, forKey: Self.autonomyLevelKey)
            triageEngine.updateAutonomyLevel(autonomyLevel)
            if replyDeliveryMode != .silentHook && autonomyLevel < .simpleTasks {
                releaseAwaitingMasterGates()
            }
            logActivity(workstreamID: nil, kind: "system", message: "调整自动化滑块 → \(autonomyLevel.shortCode) \(autonomyLevel.displayName)")
            lastBrainNote = T("自动化档位：\(autonomyLevel.shortCode) · \(autonomyLevel.displayName)", "Autonomy: \(autonomyLevel.shortCode) · \(autonomyLevel.displayName)")
        }
    }

    @Published var replyDeliveryMode: ReplyDeliveryMode {
        didSet {
            UserDefaults.standard.set(replyDeliveryMode.rawValue, forKey: Self.replyDeliveryModeKey)
            triageEngine.updateReplyDeliveryMode(replyDeliveryMode)
            if replyDeliveryMode != .silentHook {
                releaseAllParkedPendingCardGates()
                if autonomyLevel < .simpleTasks {
                    releaseAwaitingMasterGates()
                }
            }
            recomputeAttention()
            lastBrainNote = T("回复投递方式：\(replyDeliveryMode.displayName)", "Reply delivery: \(replyDeliveryMode.displayName)")
        }
    }

    let database: MasterDatabase
    private let gitInspector = GitInspector()
    private let brain = LocalCLIBrain()
    let chatBrain = LocalCLIBrain()
    private let triageEngine: TriageEngine
    private(set) var socketServer: MasterSocketServer?

    /// Replaced in tests, which must not read the user's own sessions.
    var reader = SessionReader()
    /// The Codex and Claude sessions on this Mac when Pulse last looked.
    var catalog: [NativeSession] = []
    /// What each session last reported, by session ID.
    var tracked: [String: TrackedSession] = [:]
    /// A model that cannot find something may ask the same thing until its time is up.
    static let lookupsPerMessage = 12
    var lookupsLeft = lookupsPerMessage

    private let bgQueue = DispatchQueue(label: "com.agentpulse.master.engine", qos: .utility)
    /// One at a time, so all session events share one conversation without races.
    private let masterQueue = DispatchQueue(label: "com.agentpulse.master.brain.serial", qos: .userInitiated)
    /// The user never waits for a session that is being judged.
    let chatQueue = DispatchQueue(label: "com.agentpulse.master.chat", qos: .userInitiated)

    private var storeCancellable: AnyCancellable?
    private var sessionAttentionCancellable: AnyCancellable?
    private var demoCancellable: AnyCancellable?
    private var periodicTimer: Timer?

    private(set) weak var store: StateStore?
    private var persistedByID: [String: Workstream] = [:]
    private var boardClearedAt: Date? = UserDefaults.standard.object(forKey: "agentpulse.board.clearedAt") as? Date {
        didSet { UserDefaults.standard.set(boardClearedAt, forKey: "agentpulse.board.clearedAt") }
    }
    private static let doneBoardTTL: TimeInterval = 86400
    private static let orphanNeedsYouTTL: TimeInterval = 1800
    private static let autonomyLevelKey = "agentpulse.master.autonomyLevel"
    private static let replyDeliveryModeKey = "agentpulse.master.replyDeliveryMode"

    private var acknowledgedAttentionIDs: [String: Date] = [:]
    private var attentionLastSeen: [String: Date] = [:]
    private var snoozedUntilByWorkstream: [String: Date] = [:]
    private(set) var isDemoMode: Bool = false
    @Published private(set) var pendingDeliveries = Set<String>()
    @Published private(set) var deliveryErrors = [String: String]()
    private(set) var undeliveredReplies = [String: String]()
    private(set) var mcpScriptPath: String = ""

    // Live event coordination & user feedback absorption
    private var pendingLiveEventsByGateID: [String: TriageEngine.LiveSessionEvent] = [:]
    /// Live gates the user answered from the peek before the Master did; its late verdict is dropped.
    private var humanAnsweredGateIDs = Set<String>()
    /// When the user closed a session's question here. Its state from before that is not news again.
    private var closedAt: [String: Date] = [:]
    /// Brings a card's session window forward. Replaced in tests, which must not switch windows.
    lazy var raiseWindow: (MasterDecisionCard) -> Bool = { [unowned self] in self.focusCardSession(card: $0) }
    /// Live gates that need the user and are still waiting on the Master brain. Each one shows as
    /// a provisional attention item right away, so the island pops without waiting for the LLM.
    private var awaitingMasterByGateID: [String: AwaitingMasterPeek] = [:]
    /// Items Master found nothing to decide in. A popup the user is still typing in can reply to them.
    private var settledByGateID: [String: AwaitingMasterPeek] = [:]
    private var recentEventSignatures: [String: Date] = [:]
    /// Set while Pulse answers a question about an open decision.
    var currentTurnIsQuestion = false
    /// The event a review is reading. Calls about anything else are refused.
    private var reviewing: String?
    /// Hands a reply to the session's own app. Replaced in tests, which must not write to a real session.
    var deliverNatively: (String, BackgroundReply, @escaping () -> Bool, @escaping NativeSessions.Delivery) async throws -> Void = {
        try await NativeSessions.shared.deliver($0, target: $1, stillPending: $2, receipt: $3)
    }
    /// The answer that is being written, or the last one. Read from the socket too, to know which answer a call belongs to.
    nonisolated let turns = ChatTurn.Current()
    /// Runs the turn that answers the user. Replaced in tests, which must not call a model.
    lazy var runTurn: @Sendable (LocalCLIBrain.HarnessTurnInput, MasterBrainBackend) -> Result<LocalCLIBrain.HarnessTurnOutput, LocalCLIBrain.TurnFailure> = { [chatBrain] in
        chatBrain.converse(input: $0, preferredBackend: $1)
    }
    /// Reads one session event on a branch of the conversation. Replaced in tests too.
    lazy var runReview: @Sendable (LocalCLIBrain.HarnessTurnInput, MasterBrainBackend) -> Result<LocalCLIBrain.HarnessTurnOutput, LocalCLIBrain.TurnFailure> = { [brain] in
        brain.converse(input: $0, preferredBackend: $1)
    }
    /// Writes news into the conversation, and shortens it when the second value says so.
    lazy var updateConversation: @Sendable (LocalCLIBrain.HarnessTurnInput, Bool) -> Bool = { [chatBrain] in chatBrain.updateConversation($0, shorten: $1) }
    /// Questions asked about a decision and what Pulse answered. Kept for this run only.
    @Published var cardAnswers: [String: [CardAnswer]] = [:]

    init(store: StateStore, database: MasterDatabase = MasterDatabase(), isolatedDemo: Bool = false) {
        self.store = store
        self.database = database
        self.chat = PulseChat(database: database)
        self.triageEngine = TriageEngine(database: database)

        let defaults = UserDefaults.standard
        if let rawBackend = defaults.string(forKey: "agentpulse.master.backend"),
           let parsed = MasterBrainBackend(rawValue: rawBackend) {
            self.brainBackend = parsed
        } else {
            self.brainBackend = .agy
        }

        var loadedModels: [MasterBrainBackend: String] = [:]
        for backend in MasterBrainBackend.allCases {
            if let saved = defaults.string(forKey: Self.modelKeyPrefix + backend.rawValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !saved.isEmpty {
                loadedModels[backend] = saved
            }
        }
        if loadedModels[.agy] == nil,
           let legacyAgy = defaults.string(forKey: "agentpulse.master.agyModel")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !legacyAgy.isEmpty {
            loadedModels[.agy] = legacyAgy
            defaults.set(legacyAgy, forKey: Self.modelKeyPrefix + MasterBrainBackend.agy.rawValue)
        }
        self.configuredModels = loadedModels

        if defaults.object(forKey: Self.autonomyLevelKey) != nil {
            self.autonomyLevel = MasterAutonomyLevel(rawValue: defaults.integer(forKey: Self.autonomyLevelKey)) ?? .simpleTasks
        } else if let legacyMode = defaults.string(forKey: "agentpulse.master.autonomy") {
            let migrated = MasterAutonomyLevel.fromLegacyMode(legacyMode)
            self.autonomyLevel = migrated
            defaults.set(migrated.rawValue, forKey: Self.autonomyLevelKey)
        } else {
            self.autonomyLevel = .simpleTasks
        }

        if let rawDelivery = defaults.string(forKey: Self.replyDeliveryModeKey),
           let parsedDelivery = ReplyDeliveryMode(rawValue: rawDelivery) {
            self.replyDeliveryMode = parsedDelivery
        } else {
            self.replyDeliveryMode = .visibleChat
        }
        chatCancellable = chat.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }

        if isolatedDemo {
            #if DEBUG
            if ProcessInfo.processInfo.environment["PULSE_CARD_CHECK"] == "1" {
                self.replyDeliveryMode = .background
                return
            }
            #endif
            // Earlier checks share this app's preferences. The demo must not depend on what they left.
            self.replyDeliveryMode = .visibleChat
            isDemoMode = true
            applyDemoWorkstreams(sessions: [])
            return
        }
        let loaded = database.loadWorkstreams(includeArchived: true)
        for ws in loaded {
            persistedByID[ws.id] = ws
        }
        self.workstreams = sortWorkstreams(loaded.filter { self.isOnBoard($0) })
        normalizePersistedProjectNames()
        self.activityLog = database.loadRecentActivity(limit: 50)
        self.tracked = Dictionary(database.loadTrackedSessions().map { ($0.id, $0) }) { $1 }
        // A send that was still running when the app quit has no known result.
        self.feedItems = database.loadFeedItems(limit: 120).map { item in
            guard let label = item.chosenOptionLabel, label.hasPrefix("正在发送") else { return item }
            var card = item
            card.chosenOptionLabel = "结果未确认" + label.dropFirst("正在发送".count)
            return card
        }
        chat.adopt(feedItems.filter { $0.mergeKey != nil }.map { card in
            (card, sessionName(for: card), TrackedSession.line(PeekReadingDocument.inlineExcerpt(from: card.sourceExcerpt)) ?? "")
        })
        // Any liveGateID persisted from a previous process can no longer be active.
        releaseAllParkedPendingCardGates()
        expireSupersededPendingCards()

        self.mcpScriptPath = MasterMCPServer.ensureInstalled(in: database.baseDir)
        self.triageEngine.updateAutonomyLevel(self.autonomyLevel)
        self.triageEngine.updateReplyDeliveryMode(self.replyDeliveryMode)

        self.triageEngine.onLiveSessionEvent = { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleIncomingLiveEvent(event)
            }
        }
        self.triageEngine.onGateExpired = { [weak self] gateID in
            Task { @MainActor [weak self] in
                self?.handleGateExpired(gateID)
            }
        }

        let triage = self.triageEngine
        let server = MasterSocketServer(
            socketPath: database.baseDir.appendingPathComponent("master.sock").path,
            handler: { request in
                triage.evaluate(request: request)
            },
            controlHandler: controlHandler()
        )
        self.socketOnline = server.start()
        self.socketServer = server

        prepareWorkspaces()

        let brainRef = self.brain
        let preferredBackend = self.brainBackend
        bgQueue.async { [weak self] in
            let backends = brainRef.detectAvailableBackends()
            let resolved = brainRef.resolveActiveHarnessBackend(preferred: preferredBackend)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.detectedBackends = backends
                self.activeHarnessBackend = resolved
            }
        }

        sessionAttentionCancellable = store.$sessions
            .receive(on: DispatchQueue.main)
            .sink { [weak self] sessions in
                self?.handleImmediateSessionUpdates(sessions: sessions)
            }

        storeCancellable = store.$sessions
            .debounce(for: .milliseconds(250), scheduler: DispatchQueue.main)
            .sink { [weak self] sessions in
                self?.ingest(sessions: sessions)
            }

        demoCancellable = store.$isDemoMode
            .sink { [weak self] demo in
                guard let self else { return }
                self.isDemoMode = demo
                if demo {
                    self.applyDemoWorkstreams(sessions: store.sessions)
                } else {
                    self.feedItems = self.database.loadFeedItems(limit: 120)
                    self.expireSupersededPendingCards()
                    self.ingest(sessions: store.sessions)
                }
            }

        periodicTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isDemoMode, let store = self.store else { return }
                self.ingest(sessions: store.sessions)
            }
        }
    }

    private func prepareWorkspaces() {
        guard let server = socketServer else { return }
        database.prepareMasterWorkspace(mcpScriptPath: mcpScriptPath, socketPath: server.socketPath, controlToken: server.controlToken, chatToken: server.chatToken)
    }

    /// After an answer that did not end by itself. A call it still had on its way must not count for the next one.
    /// The next one gets the new token. Antigravity reads it from its folder.
    func turnAwayLateCalls() {
        guard let server = socketServer, server.isListening else { return }
        server.renewChatToken()
        prepareWorkspaces()
    }

    func controlHandler() -> MasterSocketServer.ControlHandler {
        { [weak self, turns] request, fromChat in
            let done = DispatchSemaphore(value: 0), turn = turns.turn
            var result = MasterControlResponse(ok: false, status: "error", message: MasterPrompts.Result.unavailable, approvalId: nil, payloadJSON: nil)
            Task { @MainActor [weak self] in
                // Its answer may have ended before the call got here, and the next one begun.
                if fromChat, turn !== turns.turn || self?.socketServer?.isFromChat(request) != true {
                    result = .init(ok: false, status: "denied", message: MasterPrompts.Result.over, approvalId: nil, payloadJSON: nil)
                } else if let self {
                    if fromChat, let found = await self.lookUp(request) { result = found } else { result = self.handleControlRequest(request, fromChat: fromChat) }
                }
                done.signal()
            }
            // Searching every session for the first time takes a few seconds. The tool itself gives up after ten.
            _ = done.wait(timeout: .now() + (SessionReader.commands.contains(request.command) ? 9 : 4.5))
            return result
        }
    }

    deinit {
        periodicTimer?.invalidate()
        triageEngine.cancelAllGates()
        socketServer?.stop()
        database.cleanupMasterWorkspaceSecrets()
    }

    func shutdown() {
        periodicTimer?.invalidate()
        triageEngine.cancelAllGates()
        socketServer?.stop()
        brain.stopTurn()
        chatBrain.stopTurn()
        database.cleanupMasterWorkspaceSecrets()
        database.finishWriting()
        socketOnline = false
    }

    // MARK: - Derived Feed Metrics

    /// Cards of sessions archived in their host app are left out of every feed view.
    var pendingCards: [MasterDecisionCard] {
        feedItems
            .filter { $0.state == .pending && !isFromArchivedSession($0) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    var timelineCards: [MasterDecisionCard] {
        feedItems.filter { $0.state != .pending && !isFromArchivedSession($0) }.newestFirst()
    }

    var pendingCardCount: Int {
        pendingCards.count
    }

    /// Master tab rows with each session's cards merged: the newest card stands for the session,
    /// older ones (including superseded decisions) fold underneath it. A session with a pending
    /// decision shows only that decision card; its history folds into it.
    var mergedFeed: (pending: [MasterFeedEntry], timeline: [MasterFeedEntry]) {
        var foldedByKey: [String: [MasterDecisionCard]] = [:]

        // Pending: newest first; any extra pending card of the same session folds into the newest.
        var pendingHeads: [MasterDecisionCard] = []
        var pendingKeys = Set<String>()
        for card in pendingCards {
            if let key = card.mergeKey {
                if pendingKeys.contains(key) {
                    foldedByKey[key, default: []].append(card)
                    continue
                }
                pendingKeys.insert(key)
            }
            pendingHeads.append(card)
        }

        // Timeline: newest first; only the latest card per session stays in place.
        var timelineHeads: [MasterDecisionCard] = []
        var timelineKeys = Set<String>()
        for card in timelineCards {
            if let key = card.mergeKey, pendingKeys.contains(key) || !timelineKeys.insert(key).inserted {
                foldedByKey[key, default: []].append(card)
            } else {
                timelineHeads.append(card)
            }
        }

        func entry(_ card: MasterDecisionCard) -> MasterFeedEntry {
            let folded = card.mergeKey.flatMap { foldedByKey[$0] } ?? []
            return MasterFeedEntry(card: card, folded: folded.sorted { $0.createdAt > $1.createdAt })
        }
        return (pendingHeads.map(entry), timelineHeads.map(entry))
    }

    /// Pending cards without a live gate whose session has disappeared expire after 2 hours
    /// (matching StateStore's stale session cutoff) so dead sessions never jam the island.
    private static let orphanPendingCardTTL: TimeInterval = 7200

    /// A newer card from the same session means the session has moved on, so older pending
    /// decisions are stale: mark them expired (they fold under the newer card) and release any
    /// hook gate still held for them. Also expires orphaned pending cards from vanished sessions.
    /// A message Pulse wrote answers no question, so here and below it waits until the user sends or drops it.
    private func expireSupersededPendingCards() {
        var newestByKey: [String: Date] = [:]
        for card in feedItems {
            guard let key = card.mergeKey else { continue }
            if let seen = newestByKey[key], seen >= card.createdAt { continue }
            newestByKey[key] = card.createdAt
        }

        let now = Date()
        let activeSessionIDs = Set((store?.sessions ?? []).map(\.id))
        var changed = false
        for idx in feedItems.indices {
            let card = feedItems[idx]
            guard card.state == .pending, card.isPulseDraft != true, !pendingDeliveries.contains(card.id) else { continue }

            let isSuperseded: Bool = {
                guard let key = card.mergeKey, let newest = newestByKey[key] else { return false }
                return newest > card.createdAt
            }()
            let isStaleOrphan: Bool = {
                guard card.liveGateID == nil,
                      let sid = card.sessionID, !sid.isEmpty,
                      !activeSessionIDs.contains(sid) else { return false }
                let origin = card.eventCreatedAt ?? card.createdAt
                return now.timeIntervalSince(origin) > Self.orphanPendingCardTTL
            }()
            guard isSuperseded || isStaleOrphan else { continue }

            if isSuperseded, let key = card.mergeKey {
                let newerGateIDs = Set(feedItems.compactMap { other in
                    other.mergeKey == key && other.createdAt > card.createdAt ? other.liveGateID : nil
                })
                if let gate = card.liveGateID, !newerGateIDs.contains(gate) {
                    releaseGateNoopIfLive(gate)
                }
            }
            feedItems[idx].state = .expired
            feedItems[idx].liveGateID = nil
            feedItems[idx].updatedAt = now
            if !isDemoMode {
                database.saveFeedItem(feedItems[idx])
            }
            changed = true
        }
        if changed {
            recomputeAttention()
        }
    }

    /// True when a session has moved past `origin` (answered natively or conversation continued),
    /// meaning any pending decision card or provisional peek for that earlier turn is now stale.
    private func hasSessionContinued(_ session: AgentSession, since origin: Date) -> Bool {
        switch session.source {
        case .hook:
            let ev = (session.lastEvent ?? "").lowercased()
            if session.status.isActive && session.updatedAt > origin {
                return true
            }
            if session.startedAt > origin {
                return true
            }
            if ev == "pretooluse" && session.updatedAt > origin {
                return true
            }
            if (ev == "stop" || ev == "agent-turn-complete") && session.updatedAt > origin.addingTimeInterval(1.5) {
                return true
            }
            return false
        case .scan:
            // Transcript scans infer `.thinking`/`.tool` for ~18s after any write; require a clear
            // margin after `origin` before treating transcript activity as a new turn.
            return session.status.isActive && session.updatedAt > origin.addingTimeInterval(3.0)
        case .demo:
            return false
        }
    }

    func hasSessionContinued(sessionID: String?, since origin: Date) -> Bool {
        guard let sessionID, !sessionID.isEmpty,
              let session = store?.sessions.first(where: { $0.id == sessionID }) else {
            return false
        }
        return hasSessionContinued(session, since: origin)
    }

    /// Fast, non-debounced check on session updates so open peeks fold promptly as soon as the user
    /// answers natively or the conversation continues, without waiting for git inspection.
    func handleImmediateSessionUpdates(sessions: [AgentSession]) {
        guard !isDemoMode else { return }
        var needsRecompute = expirePendingForContinuedSessions(sessions: sessions)
        if !needsRecompute {
            let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for item in attentionItems {
                if item.id.hasPrefix("decision:"), let sid = item.primarySessionID {
                    if byID[sid]?.status != .waiting {
                        needsRecompute = true
                        break
                    }
                } else if item.id.hasPrefix("error:"), let sid = item.primarySessionID {
                    if byID[sid]?.status != .error {
                        needsRecompute = true
                        break
                    }
                }
            }
        }
        if needsRecompute {
            recomputeAttention()
        }
    }

    /// Expires pending decision cards and provisional "awaiting Master" peeks whose session has
    /// already been answered or moved on to a newer turn.
    @discardableResult
    private func expirePendingForContinuedSessions(sessions: [AgentSession]) -> Bool {
        guard !isDemoMode, !sessions.isEmpty else { return false }
        let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var changed = false

        // 1. Provisional live gates waiting on the Master brain
        let staleGates = awaitingMasterByGateID.compactMap { gateID, pending -> String? in
            guard let session = byID[pending.event.sessionID],
                  hasSessionContinued(session, since: pending.event.createdAt) else {
                return nil
            }
            return gateID
        }
        for gateID in staleGates {
            humanAnsweredGateIDs.insert(gateID)
            awaitingMasterByGateID.removeValue(forKey: gateID)
            pendingLiveEventsByGateID.removeValue(forKey: gateID)
            releaseGateNoopIfLive(gateID)
            changed = true
        }

        // Also drop live events whose Master turn is still running without a provisional peek
        let staleLiveGates = pendingLiveEventsByGateID.compactMap { gateID, event -> String? in
            guard let session = byID[event.sessionID],
                  hasSessionContinued(session, since: event.createdAt) else {
                return nil
            }
            return gateID
        }
        for gateID in staleLiveGates {
            humanAnsweredGateIDs.insert(gateID)
            pendingLiveEventsByGateID.removeValue(forKey: gateID)
            releaseGateNoopIfLive(gateID)
        }

        // 2. Pending Master decision cards whose session has continued or vanished past TTL
        let now = Date()
        for idx in feedItems.indices {
            let card = feedItems[idx]
            guard card.state == .pending, card.isPulseDraft != true, !pendingDeliveries.contains(card.id),
                  let sid = card.sessionID, !sid.isEmpty else { continue }
            let origin = card.eventCreatedAt ?? card.createdAt
            let shouldExpire: Bool
            if let session = byID[sid] {
                shouldExpire = hasSessionContinued(session, since: origin)
            } else {
                shouldExpire = card.liveGateID == nil && now.timeIntervalSince(origin) > Self.orphanPendingCardTTL
            }
            guard shouldExpire else { continue }
            if let gate = card.liveGateID {
                releaseGateNoopIfLive(gate)
            }
            feedItems[idx].state = .expired
            feedItems[idx].liveGateID = nil
            feedItems[idx].updatedAt = now
            database.saveFeedItem(feedItems[idx])
            changed = true
        }

        return changed
    }

    /// Expires older pending cards for `sessionID` when a newer turn finishes quietly (`silent_done`).
    private func expirePendingCards(forSessionID sessionID: String, olderThan cutoff: Date) {
        guard !sessionID.isEmpty else { return }
        let now = Date()
        var changed = false
        for idx in feedItems.indices {
            let card = feedItems[idx]
            guard card.state == .pending, card.isPulseDraft != true, !pendingDeliveries.contains(card.id),
                  card.sessionID == sessionID,
                  (card.eventCreatedAt ?? card.createdAt) < cutoff else { continue }
            if let gate = card.liveGateID {
                releaseGateNoopIfLive(gate)
            }
            feedItems[idx].state = .expired
            feedItems[idx].liveGateID = nil
            feedItems[idx].updatedAt = now
            if !isDemoMode {
                database.saveFeedItem(feedItems[idx])
            }
            changed = true
        }
        if changed {
            recomputeAttention()
        }
    }

    /// Puts a card under the answer Pulse is writing. The user must never find the same words twice, or a card gone that
    /// nothing took the place of. So the same words are the same card, also when the message is sent again. Other words
    /// for the same place are only taken once Pulse has said whether they replace a card of an earlier try.
    /// Returns what to tell Pulse when no new card is needed.
    private func attach(_ card: MasterDecisionCard, replaces: String?) -> MasterControlResponse? {
        func denied(_ message: String) -> MasterControlResponse { .init(ok: false, status: "denied", message: message, approvalId: nil, payloadJSON: nil) }
        let here = feedItems.filter { chat.cardsOfAnswer.contains($0.id) && $0.sessionID == card.sessionID }
        let same = here.filter { $0.written == card.written }
        if let open = same.first(where: { $0.state == .pending }) {
            chat.leftover.remove(open.id)
            return pendingDeliveries.contains(open.id) ? denied(MasterPrompts.Result.decided)
                : .init(ok: true, status: "pending_approval", message: MasterPrompts.Result.unconfirmed, approvalId: open.id, payloadJSON: nil)
        }
        if same.contains(where: \.wentThrough) { return denied(MasterPrompts.Result.decided) }

        let earlier = here.filter { chat.leftover.contains($0.id) && ($0.state == .pending || $0.wentThrough) }
        var old: MasterDecisionCard?
        // Words the user turned down before are no new wording of anything.
        if !earlier.isEmpty, same.isEmpty, replaces?.lowercased() != "none" {
            old = earlier.first { $0.id == replaces }
            guard let old else { return denied(MasterPrompts.Result.earlier(earlier)) }
            guard old.state == .pending, !pendingDeliveries.contains(old.id) else { return denied(MasterPrompts.Result.decided) }
            chat.leftover.remove(old.id)
        }
        // The same words may also still wait under an older message, which the user has now written again.
        for other in pendingCards where !pendingDeliveries.contains(other.id) {
            if other.id == old?.id || (other.written != nil && other.written == card.written && other.sessionID == card.sessionID) { expireDraft(other.id, keeping: card.liveGateID) }
        }
        chat.keep(card.id, insteadOf: old?.id)
        return nil
    }

    /// The card that takes its place may answer through the same gate.
    private func expireDraft(_ id: String, keeping gate: String?) {
        guard let idx = feedItems.firstIndex(where: { $0.id == id }) else { return }
        if feedItems[idx].liveGateID != gate { releaseGateNoopIfLive(feedItems[idx].liveGateID) }
        feedItems[idx].state = .expired
        feedItems[idx].liveGateID = nil
        feedItems[idx].updatedAt = Date()
        if !isDemoMode { database.saveFeedItem(feedItems[idx]) }
    }

    var autoHandledTodayCount: Int {
        let cal = Calendar.current
        return feedItems.filter { $0.state == .autoHandled && cal.isDateInToday($0.createdAt) }.count
    }

    // MARK: - Daily Rolling Persistent Session Tracking

    private nonisolated static let harnessSessionKeyPrefix = "agentpulse.master.harnessSession."
    private nonisolated static let harnessDateKeyPrefix = "agentpulse.master.harnessDate."
    private nonisolated static let harnessTurnCountPrefix = "agentpulse.master.harnessTurnCount."
    private nonisolated static let maxDailyHarnessTurns = 60

    nonisolated static func allPersistedMasterSessionIDs() -> Set<String> {
        let defaults = UserDefaults.standard
        var ids = Set<String>()
        for backend in [MasterBrainBackend.agy, .claude, .codex] {
            if let sid = defaults.string(forKey: harnessSessionKeyPrefix + backend.rawValue), !sid.isEmpty {
                ids.insert(sid)
                ids.insert("\(backend.rawValue)-\(sid)")
            }
        }
        return ids
    }

    private nonisolated func todayDateString() -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        return df.string(from: Date())
    }

    private nonisolated func loadPersistedSessionID(for backend: MasterBrainBackend) -> String? {
        let sid = UserDefaults.standard.string(forKey: Self.harnessSessionKeyPrefix + backend.rawValue)
        return (sid?.isEmpty == false) ? sid : nil
    }

    private nonisolated func savePersistedSessionID(_ sessionID: String?, for backend: MasterBrainBackend) {
        let key = Self.harnessSessionKeyPrefix + backend.rawValue
        if let sessionID, !sessionID.isEmpty {
            UserDefaults.standard.set(sessionID, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private nonisolated func loadPersistedDate(for backend: MasterBrainBackend) -> String? {
        UserDefaults.standard.string(forKey: Self.harnessDateKeyPrefix + backend.rawValue)
    }

    private nonisolated func savePersistedDate(_ dateStr: String, for backend: MasterBrainBackend) {
        UserDefaults.standard.set(dateStr, forKey: Self.harnessDateKeyPrefix + backend.rawValue)
    }

    private nonisolated func loadPersistedTurnCount(for backend: MasterBrainBackend) -> Int {
        UserDefaults.standard.integer(forKey: Self.harnessTurnCountPrefix + backend.rawValue)
    }

    private nonisolated func savePersistedTurnCount(_ count: Int, for backend: MasterBrainBackend) {
        UserDefaults.standard.set(count, forKey: Self.harnessTurnCountPrefix + backend.rawValue)
    }

    // Raw event excerpts belong to the live UI only, never the SQLite feed or Master prompts.
    private var peekEvidence: [String: (text: String, origin: String?, advice: String?, supersedesGateID: String?, transcriptPath: String?)] = [:]

    private func upsertFeedCard(_ card: MasterDecisionCard, evidence: String? = nil,
                                origin: String? = nil, advice: String? = nil,
                                supersedesGateID: String? = nil,
                                transcriptPath: String? = nil) {
        var card = card
        if let evidence, !evidence.isEmpty, evidence != "未收到事件原文", card.sourceExcerpt == nil {
            card.sourceExcerpt = evidence
        }
        if let transcriptPath, !transcriptPath.isEmpty, card.transcriptPath == nil {
            card.transcriptPath = transcriptPath
        }
        if let advice, !advice.isEmpty { card.advice = advice }
        if let evidence {
            peekEvidence[card.id] = (evidence, origin, advice, supersedesGateID, transcriptPath ?? card.transcriptPath)
        } else if let supersedesGateID, let existing = peekEvidence[card.id] {
            peekEvidence[card.id] = (existing.text, existing.origin, existing.advice, supersedesGateID, transcriptPath ?? existing.transcriptPath)
        }
        if card.state != .pending {
            peekEvidence.removeValue(forKey: card.id)
            undeliveredReplies[card.id] = nil
            deliveryErrors[card.id] = nil
        }
        let isNew = !feedItems.contains(where: { $0.id == card.id })
        if let idx = feedItems.firstIndex(where: { $0.id == card.id }) {
            feedItems[idx] = card
        } else {
            feedItems.append(card)
            if feedItems.count > 160 {
                // An open decision keeps its place, however much is said around it.
                var extra = feedItems.count - 160
                feedItems.removeAll { item in
                    guard extra > 0, item.state != .pending else { return false }
                    extra -= 1
                    return true
                }
                let retained = Set(feedItems.map(\.id))
                peekEvidence = peekEvidence.filter { retained.contains($0.key) }
                undeliveredReplies = undeliveredReplies.filter { retained.contains($0.key) }
                deliveryErrors = deliveryErrors.filter { retained.contains($0.key) }
                cardAnswers = cardAnswers.filter { retained.contains($0.key) }
            }
        }
        if !isDemoMode {
            database.saveFeedItem(card)
        }
        // Talking to Pulse replaces no decision, so it must not close the one being asked about.
        if isNew, card.mergeKey != nil {
            expireSupersededPendingCards()
        }
    }

    func cancelDispatchedJob(_ jobID: String) {
        if let idx = dispatchedJobs.firstIndex(where: { $0.id == jobID }) {
            dispatchedJobs[idx].status = .cancelled
            dispatchedJobs[idx].finishedAt = Date()
            dispatchedJobs[idx].outputExcerpt = "已由主人手动中止"
        }
        if let cardIdx = feedItems.firstIndex(where: { $0.activeJobID == jobID }) {
            var card = feedItems[cardIdx]
            card.chosenOptionLabel = "已中止"
            card.canRevert = false
            card.activeJobID = nil
            card.updatedAt = Date()
            upsertFeedCard(card)
        }
    }

    // MARK: - Live Session Event Handling (Stop / AskUserQuestion / Error)

    func handleIncomingLiveEvent(_ event: TriageEngine.LiveSessionEvent) {
        let contentSig = (event.lastAssistantMessage ?? event.questionJSON ?? event.errorMessage ?? "").prefix(120)
        let sigKey = "\(event.sessionID)|\(event.eventKind)|\(contentSig.hashValue)"
        let now = Date()
        recentEventSignatures = recentEventSignatures.filter { now.timeIntervalSince($0.value) < 12 }
        if recentEventSignatures[sigKey] != nil {
            _ = triageEngine.fulfillGate(event.gateID, response: HookGateResponse(action: "noop", reason: nil, ruleSource: "dedup-noop", shadowOnly: true))
            return
        }
        recentEventSignatures[sigKey] = now
        track(event)
        if !isDemoMode, let row = tracked[event.sessionID] { chat.report(event, row) }

        let ws = resolveWorkstream(id: nil, cwd: event.cwd, sessionID: event.sessionID)
        // Surface the agent's own choices immediately. A later model decision must never
        // replace these actions or select one on the user's behalf.
        if let card = triageEngine.explicitChoiceCard(for: event, workstreamID: ws?.id) {
            applyFallbackForEvent(event, workstreamID: ws?.id, explicitCard: card)
            return
        }
        pendingLiveEventsByGateID[event.gateID] = event

        guard !isDemoMode, let server = self.socketServer else {
            applyFallbackForEvent(event, workstreamID: ws?.id)
            return
        }

        let preferred = self.brainBackend
        guard let resolvedBackend = brain.resolveActiveHarnessBackend(preferred: preferred) else {
            AppLogger.shared.warn("Selected Master backend \(preferred.rawValue) is not installed; skipping LLM turn (no fallback)", category: "brain")
            applyFallbackForEvent(event, workstreamID: ws?.id)
            return
        }
        let exactModel = configuredModel(for: resolvedBackend)
        guard !exactModel.isEmpty else {
            AppLogger.shared.warn("No exact model configured for \(resolvedBackend.rawValue); skipping LLM turn (no fallback)", category: "brain")
            applyFallbackForEvent(event, workstreamID: ws?.id)
            return
        }
        let triageRef = self.triageEngine
        let workstreamID = ws?.id

        isProcessingEvent = true
        beginAwaitingMaster(event, workstreamID: workstreamID)

        let runReview = self.runReview

        masterQueue.async { [weak self] in
            guard let self else { return }

            // In silentHook mode, skip if the live gate already timed out while waiting in queue.
            // In visibleChat (or non-blocking) mode, the Stop hook never blocks waiting for user
            // input, so still run Master unless the event is stale (>120s).
            let requiresLiveGate = event.holdsBlockingGate && triageRef.currentReplyDeliveryMode() == .silentHook
            let shouldSkip = requiresLiveGate
                ? !triageRef.isGateLive(event.gateID)
                : Date().timeIntervalSince(event.createdAt) > 120
            guard !shouldSkip else {
                Task { @MainActor [weak self] in
                    self?.pendingLiveEventsByGateID.removeValue(forKey: event.gateID)
                    self?.isProcessingEvent = false
                    self?.endAwaitingMaster(event.gateID)
                    self?.settleNews(event)
                }
                return
            }

            var plan = self.planReview(event, resolvedBackend, exactModel, server)
            var result = runReview(plan.input, resolvedBackend)
            if case .failure(.lost) = result {
                // The next message from the user starts the conversation again from what AgentPulse kept.
                if plan.input.branches, let lost = plan.input.existingSessionID { self.database.forgetChatSession(lost, for: resolvedBackend) } else { self.savePersistedSessionID(nil, for: resolvedBackend) }
                plan = self.planReview(event, resolvedBackend, exactModel, server)
                result = runReview(plan.input, resolvedBackend)
            }
            var wasHandled = triageRef.consumeHandledGateFlag(event.gateID)
            if !wasHandled, case .success(let empty) = result {
                // Now and then a model says OK and decides nothing. Nothing has happened yet, so it may read the event again.
                AppLogger.shared.warn("review made no decision, asking once more: \(empty.reply.prefix(120))", category: "brain")
                result = runReview(plan.input, resolvedBackend)
                wasHandled = triageRef.consumeHandledGateFlag(event.gateID)
            }
            let output = try? result.get()
            if let output, !plan.input.branches {
                let used = output.usedBackend
                if let sid = output.sessionID, !sid.isEmpty { self.savePersistedSessionID(sid, for: used) }
                self.savePersistedTurnCount(self.loadPersistedTurnCount(for: used) + 1, for: used)
            }

            let handled = wasHandled, reviewed = plan
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.reviewing == event.gateID { self.reviewing = nil }
                self.isProcessingEvent = false
                if let output { self.activeHarnessBackend = output.usedBackend }
                if !handled {
                    self.applyFallbackForEvent(event, workstreamID: workstreamID)
                } else {
                    self.pendingLiveEventsByGateID.removeValue(forKey: event.gateID)
                }
                self.endAwaitingMaster(event.gateID)
                self.settleNews(event)
                if let output, !reviewed.input.branches, let session = output.sessionID { self.chat.tell(reviewed.told + [event.gateID], to: session) }
                self.keepUp(contextTokens: reviewed.input.branches ? output?.contextTokens : nil)
            }
        }
    }

    /// Reads the event on a branch of the conversation with the user, so Pulse judges it with everything that was said
    /// and decided there, and the user can go on talking meanwhile. Until that conversation exists, and with a CLI that
    /// cannot branch, reviews have a conversation of their own and are told what happened in this one.
    private nonisolated func planReview(_ event: TriageEngine.LiveSessionEvent, _ backend: MasterBrainBackend, _ model: String,
                                        _ server: MasterSocketServer) -> (input: LocalCLIBrain.HarnessTurnInput, told: [String]) {
        let conversation = backend.canBranch ? database.chatSession(for: backend) : nil
        let session = conversation ?? prepareEpochOnSerialQueue(backend: backend).sessionID
        return DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                reviewing = event.gateID
                let unseen = chat.unseen(by: session)
                // The folder holds the role for talking. Codex follows the one for reviews reliably only in the message itself.
                let role = conversation == nil ? "" : MasterPrompts.eventRole + "\n\n"
                return (.init(promptBody: role + MasterPrompts.sessionEvent(event, log: MasterPrompts.log(unseen), english: PulseLanguage.isEnglish),
                              workspaceDir: (conversation == nil ? database.masterWorkspaceURL : database.chatWorkspaceURL).path, mcpScriptPath: mcpScriptPath,
                              socketPath: server.socketPath, controlToken: server.controlToken, model: model, existingSessionID: session,
                              hasPreviousTurn: session != nil, timeout: 38, branches: conversation != nil), unseen.map(\.id))
            }
        }
    }

    /// Pops the island without waiting for the Master turn, which takes ten seconds or more.
    /// Its options are added to the open popup later. A Stop without a clear question is tentative:
    /// Master may still find that nothing is left to decide.
    func beginAwaitingMaster(_ event: TriageEngine.LiveSessionEvent, workstreamID: String?) {
        let preview = triageEngine.fallbackHeuristicDecision(
            for: event,
            workstreamID: workstreamID,
            level: autonomyLevel,
            dryRun: true
        )
        // The local rules will answer this one without the user.
        guard preview.card?.state != .autoHandled, !humanAnsweredGateIDs.contains(event.gateID) else { return }
        let isTentative = preview.card == nil
        // With no text there is nothing to read while waiting.
        if isTentative && event.sourceExcerpt.isEmpty { return }
        if event.holdsBlockingGate && replyDeliveryMode == .silentHook {
            guard triageEngine.isGateLive(event.gateID) else { return }
        }

        let headline = preview.card?.headline ?? T("\(event.agent.displayName) 停下了", "\(event.agent.displayName) stopped")
        awaitingMasterByGateID[event.gateID] = AwaitingMasterPeek(
            event: event,
            workstreamID: workstreamID,
            headline: headline,
            detail: preview.card?.detail,
            isTentative: isTentative
        )
        recomputeAttention()
    }

    /// Nothing to decide. The popup closes, unless the user is still using it.
    private func settle(_ pending: AwaitingMasterPeek?) {
        guard let pending else { return }
        settledByGateID = settledByGateID.filter { Date().timeIntervalSince($0.value.event.createdAt) < 600 }
        settledByGateID[pending.event.gateID] = pending
    }

    /// The same popup item once Master found nothing to decide, or nil if the session moved on.
    func settledAttention(_ item: MasterAttentionItem) -> MasterAttentionItem? {
        guard let gateID = Self.gateID(fromAwaitingAttentionID: item.id), let event = settledByGateID[gateID]?.event,
              !hasSessionContinued(sessionID: event.sessionID, since: event.createdAt) else { return nil }
        var settled = item
        settled.isAwaitingMaster = false
        settled.isTentative = false
        settled.isSettled = true
        settled.liveGateActive = false
        return settled
    }

    private func endAwaitingMaster(_ gateID: String?) {
        guard let gateID, awaitingMasterByGateID.removeValue(forKey: gateID) != nil else { return }
        recomputeAttention()
    }

    private func applyFallbackForEvent(_ event: TriageEngine.LiveSessionEvent, workstreamID: String?,
                                       explicitCard: MasterDecisionCard? = nil) {
        defer { settleNews(event) }
        pendingLiveEventsByGateID.removeValue(forKey: event.gateID)
        // Already answered by the user from the peek.
        if humanAnsweredGateIDs.contains(event.gateID) { return }
        // Drop the provisional item without recomputing yet: the fallback card below replaces it
        // in the same attention update, so an open peek swaps in place.
        let provisional = awaitingMasterByGateID.removeValue(forKey: event.gateID)
        defer { if provisional != nil { recomputeAttention() } }
        // If the session already continued natively while waiting for Master, do not surface a stale card.
        if hasSessionContinued(sessionID: event.sessionID, since: event.createdAt) {
            releaseGateNoopIfLive(event.gateID)
            return
        }
        let fb = explicitCard.map { TriageEngine.FallbackDecision(shouldAutoContinue: false, continuePrompt: nil, card: $0) }
            ?? triageEngine.fallbackHeuristicDecision(for: event, workstreamID: workstreamID, level: autonomyLevel)
        if fb.shouldAutoContinue, let prompt = fb.continuePrompt {
            let injected = triageEngine.fulfillGate(
                event.gateID,
                response: HookGateResponse(action: "continue", reason: prompt, ruleSource: "fallback-auto", shadowOnly: false)
            )
            if injected, var card = fb.card {
                card.userPrompt = Self.shownPrompt(event.userPrompt)
                upsertFeedCard(card)
                logActivity(workstreamID: workstreamID, kind: "auto", message: card.headline)
            }
        } else if var card = fb.card {
            // In visibleChat mode, user replies never go through the Stop hook: release the hook
            // immediately so the host agent finishes cleanly instead of getting stuck in loading.
            if replyDeliveryMode != .silentHook {
                releaseGateNoopIfLive(event.gateID)
                card.liveGateID = nil
            }
            card.hostApp = event.hostApp ?? linkedSessionHostApp(sessionID: event.sessionID)
            card.userPrompt = Self.shownPrompt(event.userPrompt)
            let basis = card.options.first?.rationale ?? (event.eventKind == "error" ? "会话报错" : "会话提问")
            upsertFeedCard(card, evidence: event.sourceExcerpt, origin: T("本地规则 · \(basis)", "Local rule · \(basis)"),
                           supersedesGateID: event.gateID, transcriptPath: event.transcriptPath)
            recomputeAttention()
        } else {
            settle(provisional)
            _ = triageEngine.fulfillGate(
                event.gateID,
                response: HookGateResponse(action: "noop", reason: nil, ruleSource: "fallback-silent", shadowOnly: true)
            )
            expirePendingCards(forSessionID: event.sessionID, olderThan: event.createdAt)
        }
    }

    private func handleGateExpired(_ gateID: String) {
        var changed = false
        if replyDeliveryMode == .silentHook {
            pendingLiveEventsByGateID.removeValue(forKey: gateID)
            changed = awaitingMasterByGateID.removeValue(forKey: gateID) != nil
        } else if awaitingMasterByGateID[gateID] != nil {
            // In visibleChat mode, the Stop hook unblocked on triage timeout, but Master can still
            // finish asynchronously and surface a card whose replies deliver via visible chat.
            changed = true
        }
        for idx in feedItems.indices where feedItems[idx].liveGateID == gateID {
            feedItems[idx].liveGateID = nil
            feedItems[idx].updatedAt = Date()
            if !isDemoMode {
                database.saveFeedItem(feedItems[idx])
            }
            changed = true
        }
        if changed {
            recomputeAttention()
        }
    }

    /// The stand-in for reviews that cannot branch off the conversation with the user. It starts over every day and
    /// after 60 turns, because a short one answers faster. What happened in it is written into the conversation.
    private nonisolated func prepareEpochOnSerialQueue(backend: MasterBrainBackend) -> (sessionID: String?, hasPreviousTurn: Bool) {
        let today = todayDateString()
        let oldDate = loadPersistedDate(for: backend)
        let oldSID = loadPersistedSessionID(for: backend)
        let turns = loadPersistedTurnCount(for: backend)

        let dateChanged = (oldDate != nil && oldDate != today)
        let turnCapHit = (turns >= Self.maxDailyHarnessTurns)

        if dateChanged || turnCapHit {
            savePersistedSessionID(nil, for: backend)
            savePersistedDate(today, for: backend)
            savePersistedTurnCount(0, for: backend)

            return (nil, false)
        }

        if oldDate == nil {
            savePersistedDate(today, for: backend)
        }

        return (oldSID, turns > 0)
    }

    // MARK: - Direct User Option Execution & Feedback Loop

    #if DEBUG
    func listenForDeliveryCheck(at path: String) -> Bool {
        precondition(ProcessInfo.processInfo.environment["PULSE_CARD_CHECK"] == "1" && !isDemoMode)
        let triage = triageEngine
        triage.updateReplyDeliveryMode(replyDeliveryMode)
        triage.onLiveSessionEvent = { [weak self] event in
            Task { @MainActor [weak self] in self?.handleIncomingLiveEvent(event) }
        }
        let server = MasterSocketServer(socketPath: path, handler: { triage.evaluate(request: $0) }, controlHandler: controlHandler())
        mcpScriptPath = MasterMCPServer.ensureInstalled(in: database.baseDir)
        socketServer = server
        prepareWorkspaces()
        return server.start()
    }

    func showSample(_ card: MasterDecisionCard) {
        feedItems.removeAll { $0.id == card.id }
        feedItems.append(card)
    }

    func prepareDeliveryCheck(_ card: MasterDecisionCard) {
        precondition(ProcessInfo.processInfo.environment["PULSE_CARD_CHECK"] == "1" && !isDemoMode)
        upsertFeedCard(card)
        recomputeAttention()
    }
    #endif

    private var visibleDeliveriesInFlight = 0
    var hasVisibleDeliveryInFlight: Bool { visibleDeliveriesInFlight > 0 }

    private func deliverInBackground(_ text: String, card: MasterDecisionCard, option: MasterActionOption?) {
        guard !text.isEmpty, !pendingDeliveries.contains(card.id) else { return }
        if let target = try? BackgroundReply(card: card, option: option), target.needsOriginalWindow() {
            deliverToOriginalWindow(text, card: card, option: option, agent: target.agent)
            return
        }
        guard pendingDeliveries.insert(card.id).inserted else { return }
        undeliveredReplies[card.id] = text
        deliveryErrors[card.id] = nil
        let isCurrent: () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.replyDeliveryMode == .background && self.feedItems.contains(card) && !self.isDemoMode
        }
        let finish: NativeSessions.Delivery = { [weak self] result in
            guard let self, self.pendingDeliveries.remove(card.id) != nil,
                  var current = self.feedItems.first(where: { $0.id == card.id && $0.state == .pending && $0.updatedAt == card.updatedAt }) else { return }
            switch result {
            case .success(let proof):
                if let sid = card.sessionID { self.triageEngine.resetContinueCounter(for: sid) }
                current.state = .resolved
                current.liveGateID = nil
                current.chosenOptionLabel = proof + " · " + (option?.label ?? String(text.prefix(24)))
                current.updatedAt = Date()
                self.upsertFeedCard(current)
                self.recomputeAttention()
                self.appendFeedbackForMaster(option.map { MasterPrompts.chose($0.label, on: card.headline, in: card.projectName, sent: true) }
                    ?? MasterPrompts.typed(text, on: card.headline, in: card.projectName))
                self.lastBrainNote = proof
            case .failure(let error):
                self.deliveryErrors[card.id] = error.localizedDescription
                self.lastBrainNote = error.localizedDescription
                AppLogger.shared.warn("Reply to \(card.sessionID ?? "unknown") was not sent (host \(card.hostApp ?? "unknown")): \(error.localizedDescription)", category: "reply")
                // An active Codex/Claude Desktop writer cannot be opened by a second
                // app-server. Use the already verified visible-chat path so the user's
                // text can still be entered into the original conversation.
                if case NativeRunner.Failure.busy = error,
                   let agent = card.agent,
                   let host = card.hostApp,
                   SupportedDesktopChatHost.detect(bundleID: host) != nil,
                   let sessionID = card.sessionID,
                   self.store?.sessions.contains(where: { $0.id == sessionID && $0.status.isActive }) == true {
                    let now = Date()
                    var fallback = card
                    fallback.state = .resolved
                    fallback.chosenOptionLabel = "正在发送 · " + (option?.label ?? String(text.prefix(16)))
                    fallback.updatedAt = now
                    self.upsertFeedCard(fallback)
                    self.recomputeAttention()
                    self.deliveryErrors[card.id] = nil
                    self.lastBrainNote = T("这条会话正在 \(agent.displayName) 中使用，改从原窗口发送…", "This session is in use in \(agent.displayName). Sending through its window…")
                    self.scheduleVisibleReplyDelivery(
                        replyText: text,
                        cardID: card.id,
                        optionLabel: "直接回复原会话",
                        headline: card.headline,
                        agent: agent,
                        sessionID: card.sessionID,
                        workstreamID: card.workstreamID,
                        cwd: card.cwd,
                        projectName: card.projectName,
                        hostApp: host,
                        hadLiveGate: false
                    )
                }
            }
            if let note = self.lastBrainNote { self.store?.flash(note) }
        }
        Task {
            do {
                let target = try BackgroundReply(card: card, option: option)
                guard resolveLiveGateID(preferredGateID: card.liveGateID, sessionID: card.sessionID) == nil else {
                    throw NativeRunner.Failure.busy
                }
                try await deliverNatively(text, target, isCurrent, finish)
            } catch { finish(.failure(error)) }
        }
    }

    /// Open Claude clients and Antigravity Desktop keep conversations inside their own app and
    /// offer no background input channel. Send through the original window, like the 切窗发送 mode.
    private func deliverToOriginalWindow(
        _ text: String,
        card: MasterDecisionCard,
        option: MasterActionOption?,
        agent: AgentKind
    ) {
        let gateID = resolveLiveGateID(preferredGateID: card.liveGateID, sessionID: card.sessionID)
        releaseGateNoopIfLive(gateID)
        if let sid = card.sessionID { triageEngine.resetContinueCounter(for: sid) }
        let label = option?.label ?? "已回复：\(String(text.prefix(16)))"
        lastBrainNote = agent == .agy
            ? T("Antigravity 无后台回复通道，改为切窗发送…", "Antigravity has no background reply channel. Sending through its window…")
            : T("Claude 原会话仍在客户端中打开，改为切窗发送…", "The Claude session is still open in its app. Sending through its window…")
        scheduleVisibleReplyDelivery(
            replyText: text,
            cardID: card.id,
            optionLabel: label,
            headline: card.headline,
            agent: agent,
            sessionID: card.sessionID,
            workstreamID: card.workstreamID,
            cwd: option?.targetCWD ?? card.cwd,
            projectName: card.projectName,
            transcriptPath: card.transcriptPath,
            hostApp: card.hostApp,
            hadLiveGate: gateID != nil
        )
        var current = card
        current.state = .resolved
        current.chosenOptionLabel = "正在发送 · " + label
        current.liveGateID = nil
        current.updatedAt = Date()
        upsertFeedCard(current)
        recomputeAttention()
    }

    func executeOption(_ option: MasterActionOption, onCardID cardID: String) {
        guard let idx = feedItems.firstIndex(where: { $0.id == cardID }) else { return }
        var card = feedItems[idx]

        if isDemoMode {
            card.state = .resolved
            card.chosenOptionLabel = option.kind == .reply ? "已发送 · " + option.label : option.label
            card.liveGateID = nil
            card.updatedAt = Date()
            upsertFeedCard(card)
            recomputeAttention()
            lastBrainNote = T("Demo · 已选择「\(option.label)」", "Demo · Chose “\(option.label)”")
            return
        }

        guard card.state == .pending, !pendingDeliveries.contains(cardID), card.options.contains(option) else { return }
        let resolvedAgent = option.targetAgent ?? card.agent ?? .claude
        let resolvedSession = option.targetSessionID ?? card.sessionID
        var resolvedOptionLabel = option.label

        switch option.kind {
        case .reply:
            let replyText = option.instruction(fallback: option.label)
            if let danger = triageEngine.detectCatastrophic(replyText) {
                lastBrainNote = danger
                store?.flash(danger)
                return
            }

            if replyDeliveryMode == .background {
                deliverInBackground(replyText, card: card, option: option)
                return
            }
            let gateID = resolveLiveGateID(preferredGateID: card.liveGateID, sessionID: resolvedSession)
            if replyDeliveryMode == .visibleChat {
                releaseGateNoopIfLive(gateID)
                if let sid = resolvedSession {
                    triageEngine.resetContinueCounter(for: sid)
                }
                lastBrainNote = T("正在向 \(resolvedAgent.displayName) 发送「\(option.label)」…", "Sending “\(option.label)” to \(resolvedAgent.displayName)…")
                scheduleVisibleReplyDelivery(
                    replyText: replyText,
                    cardID: card.id,
                    optionLabel: option.label,
                    headline: card.headline,
                    agent: resolvedAgent,
                    sessionID: resolvedSession,
                    workstreamID: card.workstreamID,
                    cwd: option.targetCWD ?? card.cwd,
                    projectName: card.projectName,
                    transcriptPath: card.transcriptPath,
                    hostApp: card.hostApp,
                    hadLiveGate: gateID != nil
                )
                resolvedOptionLabel = "正在发送 · " + option.label
            } else {
                let injectedLive = fulfillLiveGateForReply(
                    gateID: gateID,
                    eventKind: card.eventKind,
                    replyText: replyText,
                    ruleSource: "human-option"
                )
                if injectedLive {
                    if let sid = resolvedSession {
                        triageEngine.resetContinueCounter(for: sid)
                    }
                    appendFeedbackForMaster(MasterPrompts.chose(option.label, on: card.headline, in: card.projectName, sent: true))
                    lastBrainNote = T("已将「\(option.label)」直接回复给 \(resolvedAgent.displayName)", "Replied to \(resolvedAgent.displayName) with “\(option.label)”")
                    resolvedOptionLabel = "已发送 · " + option.label
                } else {
                    // Headless background CLI fallback is disabled: copy the reply & focus the original Provider window.
                    let focused = copyReplyAndFocusOriginalWindow(
                        replyText: replyText,
                        agent: resolvedAgent,
                        card: card,
                        sessionID: resolvedSession,
                        workstreamID: card.workstreamID,
                        cwd: option.targetCWD ?? card.cwd,
                        projectName: card.projectName
                    )
                    resolvedOptionLabel = focused ? "已复制并切回原窗口" : "已复制（通道已失效）"
                    appendFeedbackForMaster(MasterPrompts.chose(option.label, on: card.headline, in: card.projectName, sent: false))
                }
            }

        case .dispatch:
            if replyDeliveryMode == .background {
                deliveryErrors[card.id] = T("这是新任务，需在原客户端处理。", "This is a new task. Handle it in its own app.")
                store?.flash(T("这是新任务，未向其他会话发送。", "This is a new task. Nothing was sent to other sessions."))
                return
            }
            releaseGateNoopIfLive(card.liveGateID)
            let prompt = option.instruction(fallback: card.detail ?? card.headline)
            copyToPasteboard(prompt)
            _ = focusCardSession(card: card)
            resolvedOptionLabel = "已复制指令（后台派单已禁用）"
            lastBrainNote = T("已禁用后台无头派单，已复制指令到剪贴板", "Background tasks are off. The text is on the clipboard.")
            store?.flash(T("已禁用后台无头派单，已复制指令到剪贴板", "Background tasks are off. The text is on the clipboard."))

        case .focus:
            focusSession(for: card)
            return

        case .dismiss:
            releaseGateNoopIfLive(card.liveGateID)
            markClosed(card)
            appendFeedbackForMaster(MasterPrompts.closed(card.headline, in: card.projectName, opened: false))

        case .updatePolicy:
            releaseGateNoopIfLive(card.liveGateID)
            if let directive = option.policyDirective?.uppercased(),
               ["ALLOW", "ASK", "DENY"].contains(directive),
               let pattern = option.policyPattern, !pattern.isEmpty {
                database.appendUserRule(directive: directive, pattern: pattern)
                triageEngine.invalidatePolicyCache()
                logActivity(workstreamID: card.workstreamID, kind: "system", message: "写入 policy.md：[\(directive)] \(pattern)")
                lastBrainNote = T("已写入策略 [\(directive)] \(pattern)", "Rule saved: [\(directive)] \(pattern)")
                appendFeedbackForMaster(MasterPrompts.savedRule(directive, pattern))
                resolvedOptionLabel = "已写入规则"
            }
        }

        card.state = .resolved
        card.chosenOptionLabel = resolvedOptionLabel
        card.liveGateID = nil
        card.updatedAt = Date()
        upsertFeedCard(card)
        recomputeAttention()
    }

    func replyCustom(_ rawText: String, onCardID cardID: String) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let idx = feedItems.firstIndex(where: { $0.id == cardID }) else { return }
        var card = feedItems[idx]

        if isDemoMode {
            card.state = .resolved
            card.chosenOptionLabel = "已发送 · \(String(text.prefix(16)))"
            card.liveGateID = nil
            card.updatedAt = Date()
            upsertFeedCard(card)
            recomputeAttention()
            lastBrainNote = T("Demo · 已发送自定义回复", "Demo · Reply sent")
            return
        }

        if let danger = triageEngine.detectCatastrophic(text) {
            lastBrainNote = danger
            store?.flash(danger)
            return
        }

        guard card.state == .pending, !pendingDeliveries.contains(card.id) else { return }
        if replyDeliveryMode == .background {
            deliverInBackground(text, card: card, option: nil)
            return
        }
        let agent = card.agent ?? .claude
        let gateID = resolveLiveGateID(preferredGateID: card.liveGateID, sessionID: card.sessionID)
        let chosenLabel: String
        if replyDeliveryMode == .visibleChat {
            releaseGateNoopIfLive(gateID)
            if let sid = card.sessionID {
                triageEngine.resetContinueCounter(for: sid)
            }
            let label = "已回复：\(String(text.prefix(16)))"
            chosenLabel = "正在发送 · " + label
            lastBrainNote = T("正在向 \(agent.displayName) 发送回复…", "Sending a reply to \(agent.displayName)…")
            scheduleVisibleReplyDelivery(
                replyText: text,
                cardID: card.id,
                optionLabel: label,
                headline: card.headline,
                agent: agent,
                sessionID: card.sessionID,
                workstreamID: card.workstreamID,
                cwd: card.cwd,
                projectName: card.projectName,
                transcriptPath: card.transcriptPath,
                hostApp: card.hostApp,
                hadLiveGate: gateID != nil
            )
        } else {
            let injectedLive = fulfillLiveGateForReply(
                gateID: gateID,
                eventKind: card.eventKind,
                replyText: text,
                ruleSource: "human-custom-reply"
            )
            if injectedLive {
                if let sid = card.sessionID {
                    triageEngine.resetContinueCounter(for: sid)
                }
                chosenLabel = "已回复：\(String(text.prefix(16)))"
                lastBrainNote = T("已直接回复 \(agent.displayName) 原会话", "Replied to the \(agent.displayName) session")
            } else {
                let focused = copyReplyAndFocusOriginalWindow(
                    replyText: text,
                    agent: agent,
                    card: card,
                    sessionID: card.sessionID,
                    workstreamID: card.workstreamID,
                    cwd: card.cwd,
                    projectName: card.projectName
                )
                chosenLabel = focused ? "已复制并切回原窗口" : "已复制（通道已失效）"
            }
            appendFeedbackForMaster(MasterPrompts.typed(text, on: card.headline, in: card.projectName))
        }

        card.state = .resolved
        card.chosenOptionLabel = chosenLabel
        card.liveGateID = nil
        card.updatedAt = Date()
        upsertFeedCard(card)
        recomputeAttention()
    }

    func awaitingProject(for item: MasterAttentionItem) -> String? {
        guard item.isAwaitingMaster, let gate = Self.gateID(fromAwaitingAttentionID: item.id),
              let event = awaitingMasterByGateID[gate]?.event, event.sessionID == item.primarySessionID else { return nil }
        return event.cwd.map(nativePath)
    }

    /// A card for a question the user settled before Master finished reading it.
    private func provisionalCard(_ pending: AwaitingMasterPeek, id: String = UUID().uuidString) -> MasterDecisionCard {
        let event = pending.event
        let now = Date()
        return MasterDecisionCard(id: id, createdAt: now, updatedAt: now, eventCreatedAt: event.createdAt,
            sessionID: event.sessionID.isEmpty ? nil : event.sessionID, workstreamID: pending.workstreamID, agent: event.agent, projectName: event.projectName,
            eventKind: event.eventKind, headline: pending.headline, detail: pending.detail, state: .pending,
            hostApp: event.hostApp ?? linkedSessionHostApp(sessionID: event.sessionID), cwd: event.cwd, sourceExcerpt: event.sourceExcerpt,
            transcriptPath: event.transcriptPath ?? linkedSessionTranscriptPath(sessionID: event.sessionID),
            userPrompt: Self.shownPrompt(event.userPrompt))
    }

    /// Sends a typed reply from the island peek straight to the item's session.
    /// Returns the card that carries the result, or nil when nothing was sent.
    @discardableResult
    func replyToAttention(_ rawText: String, item: MasterAttentionItem) -> String? {
        if item.isNativeQuestion {
            replyNativeQuestion(rawText, item: item)
            return nil
        }
        if let cardID = item.cardID {
            replyCustom(rawText, onCardID: cardID)
            return cardID
        }
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, item.isAwaitingMaster || item.isSettled,
              let gateID = Self.gateID(fromAwaitingAttentionID: item.id),
              let pending = awaitingMasterByGateID[gateID] ?? settledByGateID[gateID] else { return nil }

        if let danger = triageEngine.detectCatastrophic(text) {
            lastBrainNote = danger
            store?.flash(danger)
            return nil
        }

        // The user answered before the Master did: the Master's later verdict for this gate is moot.
        let event = pending.event
        humanAnsweredGateIDs.insert(gateID)
        awaitingMasterByGateID.removeValue(forKey: gateID)
        settledByGateID.removeValue(forKey: gateID)
        pendingLiveEventsByGateID.removeValue(forKey: gateID)

        let sessionID = event.sessionID.isEmpty ? nil : event.sessionID
        let resolvedGateID = resolveLiveGateID(preferredGateID: gateID, sessionID: sessionID)
        let newCardID = UUID().uuidString
        if replyDeliveryMode == .background {
            if resolvedGateID == gateID { releaseGateNoopIfLive(gateID) }
            let card = provisionalCard(pending, id: newCardID)
            upsertFeedCard(card)
            recomputeAttention()
            deliverInBackground(text, card: card, option: nil)
            return newCardID
        }
        let chosenLabel: String
        if replyDeliveryMode == .visibleChat {
            releaseGateNoopIfLive(resolvedGateID)
            if let sessionID {
                triageEngine.resetContinueCounter(for: sessionID)
            }
            let label = "已回复：\(String(text.prefix(16)))"
            chosenLabel = "正在发送 · " + label
            lastBrainNote = T("正在向 \(event.agent.displayName) 发送回复…", "Sending a reply to \(event.agent.displayName)…")
            scheduleVisibleReplyDelivery(
                replyText: text,
                cardID: newCardID,
                optionLabel: label,
                headline: pending.headline,
                agent: event.agent,
                sessionID: sessionID,
                workstreamID: pending.workstreamID,
                cwd: event.cwd,
                projectName: event.projectName,
                transcriptPath: event.transcriptPath ?? linkedSessionTranscriptPath(sessionID: event.sessionID),
                hostApp: linkedSessionHostApp(sessionID: event.sessionID),
                hadLiveGate: resolvedGateID != nil
            )
        } else {
            let injectedLive = fulfillLiveGateForReply(
                gateID: resolvedGateID,
                eventKind: event.eventKind,
                replyText: text,
                ruleSource: "human-custom-reply"
            )
            if injectedLive {
                if let sessionID {
                    triageEngine.resetContinueCounter(for: sessionID)
                }
                chosenLabel = "已回复：\(String(text.prefix(16)))"
                lastBrainNote = T("已直接回复 \(event.agent.displayName) 原会话", "Replied to the \(event.agent.displayName) session")
            } else {
                let focused = copyReplyAndFocusOriginalWindow(
                    replyText: text,
                    agent: event.agent,
                    card: nil,
                    sessionID: sessionID,
                    workstreamID: pending.workstreamID,
                    cwd: event.cwd,
                    projectName: event.projectName
                )
                chosenLabel = focused ? "已复制并切回原窗口" : "已复制（通道已失效）"
            }
            appendFeedbackForMaster(MasterPrompts.typed(text, on: pending.headline, in: event.projectName))
        }

        let now = Date()
        upsertFeedCard(MasterDecisionCard(
            id: newCardID,
            createdAt: now,
            updatedAt: now,
            sessionID: sessionID,
            workstreamID: pending.workstreamID,
            agent: event.agent,
            projectName: event.projectName,
            eventKind: event.eventKind,
            headline: pending.headline,
            detail: pending.detail,
            state: .resolved,
            chosenOptionLabel: chosenLabel,
            hostApp: linkedSessionHostApp(sessionID: event.sessionID),
            cwd: event.cwd,
            sourceExcerpt: event.sourceExcerpt.isEmpty ? nil : event.sourceExcerpt,
            transcriptPath: event.transcriptPath ?? linkedSessionTranscriptPath(sessionID: event.sessionID),
            userPrompt: Self.shownPrompt(event.userPrompt)
        ))
        recomputeAttention()
        return newCardID
    }

    /// How a question was closed without an answer from here.
    enum Closing: String {
        case ignored = "不处理"
        case opened = "已打开原窗口"
    }

    private func markClosed(_ card: MasterDecisionCard) {
        guard let sid = card.sessionID, !sid.isEmpty else { return }
        // The prompt's own follow-up notification can still land after a quick close.
        closedAt[sid] = max(Date().addingTimeInterval(-Self.cardCoverageGrace), card.eventCreatedAt ?? card.createdAt)
    }

    func dismissCard(_ cardID: String, as closing: Closing = .ignored) {
        guard !pendingDeliveries.contains(cardID),
              let idx = feedItems.firstIndex(where: { $0.id == cardID && $0.state == .pending }) else { return }
        var card = feedItems[idx]
        releaseGateNoopIfLive(card.liveGateID)
        card.state = .resolved
        card.chosenOptionLabel = closing.rawValue
        card.liveGateID = nil
        card.updatedAt = Date()
        markClosed(card)
        appendFeedbackForMaster(MasterPrompts.closed(card.headline, in: card.projectName, opened: closing == .opened))
        upsertFeedCard(card)
        recomputeAttention()
    }

    /// Closes a question Master is still reading. Its later verdict is dropped, so it cannot come back.
    /// Returns the card that keeps the record.
    @discardableResult
    func closeAwaiting(_ item: MasterAttentionItem, as closing: Closing = .ignored) -> String? {
        guard item.isAwaitingMaster, let gateID = Self.gateID(fromAwaitingAttentionID: item.id),
              let pending = awaitingMasterByGateID.removeValue(forKey: gateID) else { return nil }
        humanAnsweredGateIDs.insert(gateID)
        pendingLiveEventsByGateID.removeValue(forKey: gateID)
        releaseGateNoopIfLive(gateID)
        let card = provisionalCard(pending)
        upsertFeedCard(card)
        dismissCard(card.id, as: closing)
        return card.id
    }

    func teachAskNextTime(card: MasterDecisionCard) {
        let note = MasterPrompts.askNextTime(card.headline, in: card.projectName)
        if !isDemoMode {
            database.appendMemoryNote(note)
        }
        appendFeedbackForMaster(note)

        if let idx = feedItems.firstIndex(where: { $0.id == card.id }) {
            var updated = feedItems[idx]
            updated.canRevert = false
            updated.chosenOptionLabel = "已记入：下次先问我"
            updated.updatedAt = Date()
            upsertFeedCard(updated)
        }
        lastBrainNote = T("已记入 MEMORY.md：此类操作下次先问你", "Saved to MEMORY.md: ask you first next time")
        logActivity(workstreamID: card.workstreamID, kind: "system", message: "纠偏偏好写入 MEMORY.md：\(card.headline)")
    }

    private func resolveLiveGateID(preferredGateID: String?, sessionID: String?) -> String? {
        if let preferredGateID, !preferredGateID.isEmpty, triageEngine.isGateLive(preferredGateID) {
            return preferredGateID
        }
        if let sessionID, !sessionID.isEmpty {
            return triageEngine.activeLiveGateID(forSessionID: sessionID)
        }
        return nil
    }

    private func fulfillLiveGateForReply(gateID: String?, eventKind: String, replyText: String, ruleSource: String) -> Bool {
        guard let gateID, eventKind != "question" else { return false }
        return triageEngine.fulfillGate(
            gateID,
            response: HookGateResponse(
                action: "continue",
                reason: replyText,
                ruleSource: ruleSource,
                shadowOnly: false
            )
        )
    }

    private func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    /// Fallback when a live Stop gate is no longer active: never spawns a headless background CLI;
    /// copies the reply to the clipboard and jumps to the original Provider window for manual paste.
    @discardableResult
    private func copyReplyAndFocusOriginalWindow(
        replyText: String,
        agent: AgentKind,
        card: MasterDecisionCard?,
        sessionID: String?,
        workstreamID: String?,
        cwd: String?,
        projectName: String
    ) -> Bool {
        copyToPasteboard(replyText)
        var focused = false
        if let card {
            focused = focusCardSession(card: card)
        }
        if !focused, let sessionID, !sessionID.isEmpty,
           let session = store?.sessions.first(where: { $0.id == sessionID }) {
            focused = store?.focus(session: session) ?? false
        }
        if !focused, let ws = resolveWorkstream(id: workstreamID, cwd: cwd, sessionID: sessionID) {
            focused = focusPrimarySession(for: ws)
        }
        let message = focused
            ? T("实时通道已结束，已复制回复并切回 \(agent.displayName) 原窗口，请 ⌘V 发送", "The live channel has ended. The reply is copied and \(agent.displayName) is open. Paste it with ⌘V.")
            : T("实时通道已结束，已复制回复到剪贴板，请切回 \(projectName) 粘贴发送", "The live channel has ended. The reply is copied. Paste it in \(projectName).")
        lastBrainNote = message
        store?.flash(message)
        return focused
    }

    /// Answers an interactive Antigravity native `ask_question` by selecting one of its options via AX.
    func answerNativeQuestion(option: MasterActionOption, item: MasterAttentionItem) {
        guard item.isNativeQuestion, item.agent == .agy else { return }
        let optionText = option.instruction(fallback: option.label)
        deliverNativeAntigravityQuestion(optionText: optionText, customText: nil, label: option.label, item: item)
    }

    /// Answers an interactive Antigravity native `ask_question` via its "Other" custom input field.
    func replyNativeQuestion(_ rawText: String, item: MasterAttentionItem) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, item.isNativeQuestion, item.agent == .agy else { return }
        if let danger = triageEngine.detectCatastrophic(text) {
            lastBrainNote = danger
            store?.flash(danger)
            return
        }
        deliverNativeAntigravityQuestion(optionText: nil, customText: text, label: String(text.prefix(16)), item: item)
    }

    private func deliverNativeAntigravityQuestion(
        optionText: String?,
        customText: String?,
        label: String,
        item: MasterAttentionItem
    ) {
        let matchedSession = item.primarySessionID.flatMap { sid in
            store?.sessions.first(where: { $0.id == sid })
        }
        let cwd = matchedSession?.cwd ?? workstreams.first(where: { $0.id == item.workstreamID })?.repoPath
        lastBrainNote = T("正在 Antigravity 原生提问中选择「\(label)」…", "Selecting “\(label)” in Antigravity…")
        visibleDeliveriesInFlight += 1
        Task { @MainActor [weak self] in
            defer { self?.visibleDeliveriesInFlight = max(0, (self?.visibleDeliveriesInFlight ?? 1) - 1) }
            guard let self, let store = self.store else { return }
            let outcome = await store.answerAntigravityQuestion(
                optionText: optionText,
                customText: customText,
                session: matchedSession,
                sessionID: item.primarySessionID,
                projectName: item.projectName,
                cwd: cwd,
                transcriptPath: item.transcriptPath ?? matchedSession?.transcriptPath,
                hostApp: item.hostApp ?? matchedSession?.hostApp
            )
            switch outcome {
            case .sentViaUI(let appName):
                self.acknowledgeAttention(item)
                let msg = T("已在 \(appName) 提交选择：\(label)", "Submitted in \(appName): \(label)")
                self.lastBrainNote = msg
                store.flash(msg)
                self.appendFeedbackForMaster(MasterPrompts.chose(label, on: item.title, in: item.projectName, sent: true))
            case .sentViaTmux(let pane):
                self.acknowledgeAttention(item)
                let msg = "已发送至 tmux (\(pane))"
                self.lastBrainNote = msg
                store.flash(msg)
            case .copiedAndFocused(_, let reason), .copiedOnly(let reason):
                self.lastBrainNote = reason
                store.flash(reason)
            }
        }
    }

    private func scheduleVisibleReplyDelivery(
        replyText: String,
        cardID: String,
        optionLabel: String,
        headline: String,
        agent: AgentKind,
        sessionID: String?,
        workstreamID: String?,
        cwd: String?,
        projectName: String,
        transcriptPath: String? = nil,
        hostApp: String?,
        hadLiveGate: Bool
    ) {
        let matchedSession: AgentSession? = {
            if let sid = sessionID, !sid.isEmpty,
               let exact = store?.sessions.first(where: { $0.id == sid }) {
                return exact
            }
            if let ws = resolveWorkstream(id: workstreamID, cwd: cwd, sessionID: sessionID) {
                return store?.sessions.first(where: { ws.sessionIDs.contains($0.id) })
            }
            return nil
        }()

        visibleDeliveriesInFlight += 1
        Task { @MainActor [weak self] in
            defer { self?.visibleDeliveriesInFlight = max(0, (self?.visibleDeliveriesInFlight ?? 1) - 1) }
            guard let self, let store = self.store else { return }
            let outcome = await store.deliverVisibleReply(
                replyText,
                session: matchedSession,
                agent: agent,
                sessionID: sessionID,
                projectName: projectName,
                cwd: cwd,
                transcriptPath: transcriptPath ?? matchedSession?.transcriptPath,
                hostApp: hostApp ?? matchedSession?.hostApp,
                hadLiveGate: hadLiveGate
            )

            switch outcome {
            case .sentViaTmux(let pane):
                self.markSent(cardID: cardID)
                let msg = "已发送至 tmux (\(pane))"
                self.lastBrainNote = msg
                store.flash(msg)
                self.appendFeedbackForMaster(MasterPrompts.chose(optionLabel, on: headline, in: projectName, sent: true))

            case .sentViaUI(let appName):
                self.markSent(cardID: cardID)
                let msg = "已发送消息至 \(appName)"
                self.lastBrainNote = msg
                store.flash(msg)
                self.appendFeedbackForMaster(MasterPrompts.chose(optionLabel, on: headline, in: projectName, sent: true))

            case .copiedAndFocused(_, let reason):
                self.lastBrainNote = reason
                store.flash(reason)
                self.updateResolvedCardLabel(cardID: cardID, label: "已复制并切回原窗口")
                self.appendFeedbackForMaster(MasterPrompts.chose(optionLabel, on: headline, in: projectName, sent: false))

            case .copiedOnly(let reason):
                self.lastBrainNote = reason
                store.flash(reason)
                self.updateResolvedCardLabel(cardID: cardID, label: "已复制（请 ⌘V 发送）")
                self.appendFeedbackForMaster(MasterPrompts.chose(optionLabel, on: headline, in: projectName, sent: false))
            }
        }
    }

    /// The card settles before the window has taken the text. Say so only once it has.
    private func markSent(cardID: String) {
        guard let label = feedItems.first(where: { $0.id == cardID })?.chosenOptionLabel, label.hasPrefix("正在发送") else { return }
        updateResolvedCardLabel(cardID: cardID, label: "已发送" + label.dropFirst("正在发送".count))
    }

    /// Why this text must not be typed into an agent's window, if there is a reason.
    func refusal(for text: String) -> String? { triageEngine.detectCatastrophic(text) }

    private func updateResolvedCardLabel(cardID: String, label: String) {
        guard let idx = feedItems.firstIndex(where: { $0.id == cardID }) else { return }
        var card = feedItems[idx]
        card.chosenOptionLabel = label
        card.updatedAt = Date()
        upsertFeedCard(card)
    }

    private func releaseGateNoopIfLive(_ gateID: String?) {
        guard let gateID else { return }
        _ = triageEngine.fulfillGate(
            gateID,
            response: HookGateResponse(action: "noop", reason: nil, ruleSource: "released-noop", shadowOnly: true)
        )
    }

    /// What the user does on a card is part of the conversation with Pulse.
    private func appendFeedbackForMaster(_ note: String) {
        guard !isDemoMode else { return }
        chat.note(note)
    }

    // MARK: - Token-Authenticated Control Plane (Called by Master MCP via master.sock)

    /// `fromChat` is the conversation with the user. It is told apart by its own token, since a session may be judged at the same time.
    func handleControlRequest(_ req: MasterControlRequest, fromChat: Bool = false) -> MasterControlResponse {
        // Whatever a review reads in a session, it can do no more than decide about that one event.
        if !fromChat, req.command.lowercased() != "get_state" {
            let isItsEvent = reviewing == nil || req.gateId?.trimmingCharacters(in: .whitespacesAndNewlines) == reviewing
            guard req.command.lowercased() == "handle_session_event", isItsEvent else {
                return MasterControlResponse(ok: false, status: "denied", message: MasterPrompts.Result.onlyTheEvent, approvalId: nil, payloadJSON: nil)
            }
        }
        // Stopped means stopped, also for a call that was already on its way.
        if fromChat, turns.turn?.isStopped == true {
            return MasterControlResponse(ok: false, status: "denied", message: MasterPrompts.Result.over, approvalId: nil, payloadJSON: nil)
        }
        if fromChat, currentTurnIsQuestion, req.command.lowercased() != "get_state" {
            return MasterControlResponse(ok: false, status: "denied", message: MasterPrompts.Result.onlyAsking, approvalId: nil, payloadJSON: nil)
        }
        switch req.command.lowercased() {
        case "get_state":
            return buildControlStateResponse(include: req.include ?? [])

        case "handle_session_event" where fromChat:
            return MasterControlResponse(ok: false, status: "denied", message: MasterPrompts.Result.noEvent, approvalId: nil, payloadJSON: nil)

        case "handle_session_event":
            return processSessionEventDecision(req)

        case "focus_session":
            if let ws = resolveWorkstream(id: req.workstreamId, cwd: req.cwd, sessionID: req.sessionId) {
                let ok = focusPrimarySession(for: ws)
                return MasterControlResponse(
                    ok: ok,
                    status: ok ? "executed" : "error",
                    message: ok ? MasterPrompts.Result.ok : MasterPrompts.Result.notFound,
                    approvalId: nil,
                    payloadJSON: nil
                )
            }
            if let sid = req.sessionId, let store, let session = store.sessions.first(where: { $0.id == sid }) {
                let ok = store.focus(session: session)
                return MasterControlResponse(
                    ok: ok,
                    status: ok ? "executed" : "error",
                    message: ok ? MasterPrompts.Result.ok : MasterPrompts.Result.notFound,
                    approvalId: nil,
                    payloadJSON: nil
                )
            }
            return MasterControlResponse(ok: false, status: "error", message: MasterPrompts.Result.notFound, approvalId: nil, payloadJSON: nil)

        case "save_memory":
            guard let note = req.memoryNote?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty else {
                return MasterControlResponse(ok: false, status: "error", message: MasterPrompts.Result.invalid("note"), approvalId: nil, payloadJSON: nil)
            }
            database.appendMemoryNote(note)
            logActivity(workstreamID: nil, kind: "system", message: "写入 MEMORY.md：\(String(note.prefix(60)))")
            return MasterControlResponse(ok: true, status: "executed", message: MasterPrompts.Result.ok, approvalId: nil, payloadJSON: nil)

        case "update_workstream":
            guard let ws = resolveWorkstream(id: req.workstreamId, cwd: req.cwd, sessionID: req.sessionId) else {
                return MasterControlResponse(ok: false, status: "error", message: MasterPrompts.Result.notFound, approvalId: nil, payloadJSON: nil)
            }
            switch (req.action ?? "").lowercased() {
            case "mark_done":
                markWorkstreamDone(ws)
                return MasterControlResponse(ok: true, status: "executed", message: MasterPrompts.Result.ok, approvalId: nil, payloadJSON: nil)
            case "archive":
                archiveWorkstream(ws)
                return MasterControlResponse(ok: true, status: "executed", message: MasterPrompts.Result.ok, approvalId: nil, payloadJSON: nil)
            case "escalate":
                var updated = ws
                updated.status = .needsYou
                updated.attentionReason = req.reason ?? "Master 请求你亲自拍板"
                updated.recommendation = req.recommendation
                updated.updatedAt = Date()
                persistedByID[ws.id] = updated
                workstreams = sortWorkstreams(Array(persistedByID.values).filter { self.isOnBoard($0) })
                persistAndMirror()
                recomputeAttention()
                return MasterControlResponse(ok: true, status: "executed", message: MasterPrompts.Result.ok, approvalId: nil, payloadJSON: nil)
            default:
                return MasterControlResponse(ok: false, status: "error", message: MasterPrompts.Result.invalid("action"), approvalId: nil, payloadJSON: nil)
            }

        case "reply_session", "spawn_task", "update_policy":
            return writeCard(req)

        default:
            return MasterControlResponse(ok: false, status: "error", message: MasterPrompts.Result.invalid("command"), approvalId: nil, payloadJSON: nil)
        }
    }

    private func processSessionEventDecision(_ req: MasterControlRequest) -> MasterControlResponse {
        // An empty decision would become a card that says nothing. Pulse can correct it, and otherwise the local rules decide.
        let isDone = req.decision?.lowercased() == "silent_done"
        if !isDone, req.headline?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false || req.options?.isEmpty != false {
            return MasterControlResponse(ok: false, status: "error", message: MasterPrompts.Result.invalid("headline or options. `propose_or_auto` needs both"), approvalId: nil, payloadJSON: nil)
        }
        let gateID = req.gateId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let gateID, !gateID.isEmpty {
            triageEngine.markGateHandled(gateID)
        }

        // The Master answered: retire the provisional peek item. Recompute once on the way out, after
        // any card below exists, so an open peek is replaced in place rather than folded.
        let provisional = gateID.flatMap { awaitingMasterByGateID.removeValue(forKey: $0) }
        defer { if provisional != nil { recomputeAttention() } }

        if let gateID, humanAnsweredGateIDs.contains(gateID) {
            pendingLiveEventsByGateID.removeValue(forKey: gateID)
            return MasterControlResponse(ok: true, status: "executed", message: MasterPrompts.Result.handled, approvalId: nil, payloadJSON: nil)
        }

        let liveEvent = gateID.flatMap { pendingLiveEventsByGateID[$0] }
        let sessionID = liveEvent?.sessionID ?? req.sessionId ?? ""
        if let liveEvent, hasSessionContinued(sessionID: liveEvent.sessionID, since: liveEvent.createdAt) {
            if let gateID, !gateID.isEmpty {
                pendingLiveEventsByGateID.removeValue(forKey: gateID)
                releaseGateNoopIfLive(gateID)
            }
            return MasterControlResponse(ok: true, status: "executed", message: MasterPrompts.Result.handled, approvalId: nil, payloadJSON: nil)
        }
        let ws = resolveWorkstream(id: req.workstreamId, cwd: liveEvent?.cwd ?? req.cwd, sessionID: sessionID.isEmpty ? nil : sessionID)
        let agent = liveEvent?.agent ?? req.agent.flatMap { AgentKind(rawValue: $0.lowercased()) } ?? ws?.agents.first ?? .claude
        let cwd = liveEvent?.cwd ?? req.cwd ?? ws?.repoPath
        let projectName = liveEvent?.projectName ?? ws?.projectName ?? cwd.map { URL(fileURLWithPath: $0).lastPathComponent } ?? agent.displayName
        let eventKind = liveEvent?.eventKind ?? "stop"

        if isDone {
            settle(provisional)
            if let gateID, !gateID.isEmpty {
                _ = triageEngine.fulfillGate(
                    gateID,
                    response: HookGateResponse(action: "noop", reason: nil, ruleSource: "master-silent-done", shadowOnly: false)
                )
            }
            if !sessionID.isEmpty {
                triageEngine.resetContinueCounter(for: sessionID)
                expirePendingCards(forSessionID: sessionID, olderThan: liveEvent?.createdAt ?? Date())
            }
            return MasterControlResponse(ok: true, status: "executed", message: MasterPrompts.Result.ok, approvalId: nil, payloadJSON: nil)
        }

        // Build options list (max 3); headless dispatch options are disabled.
        let recIdx = req.recommendedIndex ?? 0
        var builtOptions: [MasterActionOption] = []
        for (idx, rawOpt) in (req.options ?? []).enumerated() {
            let kind = MasterActionKind(rawValue: rawOpt.kind.lowercased()) ?? .reply
            if kind == .dispatch { continue }
            if builtOptions.count >= 3 { break }
            let targetAgent = rawOpt.targetAgent.flatMap { AgentKind(rawValue: $0.lowercased()) } ?? agent
            let isRec = rawOpt.isRecommended ?? (idx == recIdx)
            let rationale = rawOpt.rationale?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            builtOptions.append(MasterActionOption(
                id: UUID().uuidString,
                // Buttons show plain text, so a copied option loses its bold marks.
                label: rawOpt.label.replacingOccurrences(of: "**", with: ""),
                kind: kind,
                isRecommended: isRec,
                requiredLevel: rawOpt.requiredLevel ?? 2,
                replyText: rawOpt.replyText,
                targetAgent: targetAgent,
                targetCWD: rawOpt.targetCwd ?? cwd,
                targetSessionID: liveEvent?.sessionID ?? rawOpt.targetSessionId ?? (sessionID.isEmpty ? nil : sessionID),
                taskTitle: rawOpt.taskTitle,
                policyDirective: rawOpt.policyDirective,
                policyPattern: rawOpt.policyPattern,
                rationale: rationale.isEmpty ? nil : rationale,
                effect: rawOpt.effect
            ))
        }

        let noOptions = builtOptions.isEmpty
        if noOptions {
            builtOptions.append(MasterActionOption(
                id: UUID().uuidString,
                label: T("去终端看", "Open the session"),
                kind: .focus,
                isRecommended: true,
                requiredLevel: 0,
                targetAgent: agent,
                targetCWD: cwd,
                targetSessionID: sessionID.isEmpty ? nil : sessionID
            ))
        }

        let headline = (req.headline?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "\(agent.displayName) 需要确认下一步"
        let detail = req.detail?.trimmingCharacters(in: .whitespacesAndNewlines)

        // Check whether recommended option qualifies for automatic execution under current autonomyLevel slider
        let recOption = builtOptions.first(where: \.isRecommended) ?? builtOptions[0]
        let effReq = triageEngine.effectiveRequiredLevel(
            for: recOption,
            eventKind: eventKind,
            sessionID: sessionID,
            currentLevel: autonomyLevel
        )

        if effReq <= autonomyLevel.rawValue && recOption.kind == .reply {
            let text = recOption.instruction(fallback: recOption.label)
            let resolvedGateID = resolveLiveGateID(preferredGateID: gateID, sessionID: sessionID.isEmpty ? nil : sessionID)
            let injected = fulfillLiveGateForReply(
                gateID: resolvedGateID,
                eventKind: eventKind,
                replyText: text,
                ruleSource: "master-auto-\(autonomyLevel.shortCode)"
            )
            if injected {
                if !sessionID.isEmpty {
                    triageEngine.bumpContinueCounter(for: sessionID)
                }
                let now = Date()
                let card = MasterDecisionCard(
                    id: UUID().uuidString,
                    createdAt: now,
                    updatedAt: now,
                    sessionID: sessionID.isEmpty ? nil : sessionID,
                    workstreamID: ws?.id,
                    agent: agent,
                    projectName: projectName,
                    eventKind: eventKind,
                    headline: "已直接回复 \(agent.displayName)：\(recOption.label)",
                    detail: text,
                    state: .autoHandled,
                    options: [],
                    canRevert: true,
                    activeJobID: nil,
                    hostApp: liveEvent?.hostApp ?? linkedSessionHostApp(sessionID: sessionID),
                    cwd: cwd,
                    sourceExcerpt: liveEvent?.sourceExcerpt,
                    transcriptPath: liveEvent?.transcriptPath ?? linkedSessionTranscriptPath(sessionID: sessionID),
                    userPrompt: Self.shownPrompt(liveEvent?.userPrompt)
                )
                upsertFeedCard(card)
                logActivity(workstreamID: ws?.id, kind: "auto", message: "[\(autonomyLevel.shortCode)] \(card.headline)")
                return MasterControlResponse(
                    ok: true,
                    status: "executed",
                    message: MasterPrompts.Result.sent,
                    approvalId: nil,
                    payloadJSON: nil
                )
            }
            // Live gate expired before Master finished: never spawn a headless CLI; fall through to pending card.
        }

        // Otherwise surface 1-click decision card on Dynamic Island Peek + Master Feed
        let source = [liveEvent?.userPrompt, liveEvent?.lastAssistantMessage, liveEvent?.errorMessage, liveEvent?.sourceExcerpt]
            .compactMap { $0 }.joined(separator: "\n")
        let now = Date()
        let activeGateID: String?
        if replyDeliveryMode != .silentHook {
            // Never keep the Stop hook parked waiting for human input in visibleChat mode.
            releaseGateNoopIfLive(gateID)
            activeGateID = nil
        } else {
            activeGateID = (gateID != nil && !gateID!.isEmpty && triageEngine.isGateLive(gateID!)) ? gateID : nil
        }
        let card = MasterDecisionCard(
            id: UUID().uuidString,
            createdAt: now,
            updatedAt: now,
            eventCreatedAt: liveEvent?.createdAt,
            sessionID: sessionID.isEmpty ? nil : sessionID,
            workstreamID: ws?.id,
            agent: agent,
            projectName: projectName,
            eventKind: eventKind,
            headline: headline,
            detail: detail,
            state: .pending,
            options: builtOptions,
            liveGateID: activeGateID,
            hostApp: liveEvent?.hostApp ?? linkedSessionHostApp(sessionID: sessionID),
            cwd: cwd,
            sourceExcerpt: liveEvent?.sourceExcerpt,
            transcriptPath: liveEvent?.transcriptPath ?? linkedSessionTranscriptPath(sessionID: sessionID),
            userPrompt: Self.shownPrompt(liveEvent?.userPrompt),
            facts: CardFacts.grounded(title: req.factsTitle, rows: req.facts ?? [], in: source)
        )
        let origin = noOptions ? T("本地补充 · Master 未给选项", "Added locally · Pulse gave no choices")
            : T("Master 建议 · 自动门槛 \(effReq > 4 ? "需人工确认" : "L\(effReq)")，当前 \(autonomyLevel.shortCode)",
                "Pulse suggests · automatic from \(effReq > 4 ? "never" : "L\(effReq)"), now \(autonomyLevel.shortCode)")
        upsertFeedCard(card, evidence: liveEvent?.sourceExcerpt ?? "未收到事件原文", origin: origin,
                       advice: noOptions || detail == headline || detail?.isEmpty != false ? nil : detail,
                       supersedesGateID: gateID, transcriptPath: liveEvent?.transcriptPath)
        recomputeAttention()
        return MasterControlResponse(
            ok: true,
            status: "pending_approval",
            message: MasterPrompts.Result.waiting,
            approvalId: card.id,
            payloadJSON: nil
        )
    }

    /// Only for the conversation with the user, and only while an answer is being written.
    private func writeCard(_ req: MasterControlRequest) -> MasterControlResponse {
        // The answer has ended, so the card would belong to no message.
        guard chat.isReplying else {
            return MasterControlResponse(ok: false, status: "denied", message: MasterPrompts.Result.over, approvalId: nil, payloadJSON: nil)
        }
        let cmd = req.command.lowercased()
        let inspectionText = [req.cwd, req.prompt, req.pattern].compactMap { $0 }.joined(separator: " ")
        if triageEngine.detectCatastrophic(inspectionText) != nil {
            return MasterControlResponse(ok: false, status: "denied", message: MasterPrompts.Result.unsafe, approvalId: nil, payloadJSON: nil)
        }

        let ws = resolveWorkstream(id: req.workstreamId, cwd: req.cwd, sessionID: req.sessionId)
        let now = Date()

        switch cmd {
        case "reply_session":
            guard let prompt = req.prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty else {
                return MasterControlResponse(ok: false, status: "error", message: MasterPrompts.Result.invalid("prompt"), approvalId: nil, payloadJSON: nil)
            }
            // The user decides by the name on the card, so a session that cannot be named gets no message.
            guard let sessionID = req.sessionId ?? ws?.sessionIDs.last, let known = sessionRows().first(where: { $0.id == sessionID }),
                  let agent = AgentKind(rawValue: known.agent) else {
                return MasterControlResponse(ok: false, status: "error", message: MasterPrompts.Result.notFound, approvalId: nil, payloadJSON: nil)
            }
            let cwd = known.cwd ?? req.cwd ?? ws?.repoPath ?? FileManager.default.homeDirectoryForCurrentUser.path
            let projectName = known.project

            let activeGateID = resolveLiveGateID(preferredGateID: req.gateId, sessionID: sessionID)
            if activeGateID == nil && replyDeliveryMode == .silentHook {
                return MasterControlResponse(
                    ok: false,
                    status: "denied",
                    message: MasterPrompts.Result.noGate,
                    approvalId: nil,
                    payloadJSON: nil
                )
            }

            let opt = MasterActionOption(
                id: UUID().uuidString,
                label: "直接回复原会话",
                kind: .reply,
                isRecommended: true,
                requiredLevel: 2,
                replyText: prompt,
                targetAgent: agent,
                targetCWD: cwd,
                targetSessionID: sessionID
            )
            // Talking to Pulse is not permission to act. What the user asks for in a message is written on a card to confirm.
            let pendingGateID: String?
            if replyDeliveryMode != .silentHook {
                releaseGateNoopIfLive(activeGateID)
                pendingGateID = nil
            } else {
                pendingGateID = activeGateID
            }
            let title = known.title
            let card = MasterDecisionCard(
                id: UUID().uuidString,
                createdAt: now,
                updatedAt: now,
                isPulseDraft: true,
                sessionID: sessionID,
                workstreamID: ws?.id,
                agent: agent,
                projectName: projectName,
                eventKind: "stop",
                headline: T("把 Pulse 写的这条消息发给「\(title)」？", "Send this message from Pulse to “\(title)”?"),
                detail: prompt,
                state: .pending,
                options: [
                    opt,
                    MasterActionOption(id: UUID().uuidString, label: T("不发送", "Don’t send"), kind: .dismiss, isRecommended: false, requiredLevel: 0)
                ],
                liveGateID: pendingGateID,
                hostApp: linkedSessionHostApp(sessionID: sessionID),
                cwd: cwd,
                transcriptPath: linkedSessionTranscriptPath(sessionID: sessionID)
            )
            if let answer = attach(card, replaces: req.replaces) { return answer }
            upsertFeedCard(card, evidence: prompt)
            recomputeAttention()
            return MasterControlResponse(ok: true, status: "pending_approval", message: MasterPrompts.Result.unconfirmed, approvalId: card.id, payloadJSON: nil)

        case "spawn_task":
            return MasterControlResponse(
                ok: false,
                status: "denied",
                message: MasterPrompts.Result.noDispatch,
                approvalId: nil,
                payloadJSON: nil
            )

        case "update_policy":
            let pattern = (req.pattern ?? "").split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            guard let directive = req.directive?.uppercased(), !pattern.isEmpty, let question = Self.ruleQuestion(directive, pattern) else {
                return MasterControlResponse(ok: false, status: "error", message: MasterPrompts.Result.invalid("directive or pattern"), approvalId: nil, payloadJSON: nil)
            }
            // At every level. Pulse reads what sessions say, and a sentence in there must not change what it may do alone.
            let card = MasterDecisionCard(
                id: UUID().uuidString,
                createdAt: now,
                updatedAt: now,
                isPulseDraft: true,
                projectName: T("Pulse 的规则", "Pulse’s rules"),
                eventKind: "stop",
                headline: question,
                detail: T("会写进 policy.md：[\(directive)] \(pattern)\n回复内容、按钮文字或项目路径里出现这段文字都算。",
                          "Goes into policy.md: [\(directive)] \(pattern)\nIt counts when the reply, the button or the project path contains this text."),
                state: .pending,
                options: [
                    MasterActionOption(
                        id: UUID().uuidString,
                        label: T("写入规则", "Save the rule"),
                        kind: .updatePolicy,
                        isRecommended: true,
                        requiredLevel: 3,
                        policyDirective: directive,
                        policyPattern: pattern
                    ),
                    MasterActionOption(id: UUID().uuidString, label: T("不写入", "Don’t save"), kind: .dismiss, isRecommended: false, requiredLevel: 0)
                ]
            )
            if let answer = attach(card, replaces: req.replaces) { return answer }
            upsertFeedCard(card, evidence: card.detail ?? question)
            recomputeAttention()
            return MasterControlResponse(ok: true, status: "pending_approval", message: MasterPrompts.Result.unconfirmed, approvalId: card.id, payloadJSON: nil)

        default:
            return MasterControlResponse(ok: false, status: "error", message: MasterPrompts.Result.invalid("command"), approvalId: nil, payloadJSON: nil)
        }
    }

    /// What a rule means for the user. Nil when there is no such rule.
    private static func ruleQuestion(_ directive: String, _ pattern: String) -> String? {
        switch directive {
        case "ALLOW": T("以后含有「\(pattern)」的回复，Pulse 可以不问你就发送？", "Let Pulse send replies containing “\(pattern)” without asking you?")
        case "ASK": T("以后含有「\(pattern)」的回复，都先问你？", "Always ask you before sending a reply containing “\(pattern)”?")
        case "DENY": T("以后含有「\(pattern)」的回复，Pulse 都不能自己发送？", "Never let Pulse send a reply containing “\(pattern)” by itself?")
        default: nil
        }
    }

    private func clearCardLiveGate(_ cardID: String) {
        guard let idx = feedItems.firstIndex(where: { $0.id == cardID }) else { return }
        var card = feedItems[idx]
        guard let gateID = card.liveGateID else { return }
        releaseGateNoopIfLive(gateID)
        card.liveGateID = nil
        card.updatedAt = Date()
        upsertFeedCard(card)
    }

    private func releaseAllParkedPendingCardGates() {
        var changed = false
        let now = Date()
        for idx in feedItems.indices {
            guard let gateID = feedItems[idx].liveGateID else { continue }
            releaseGateNoopIfLive(gateID)
            feedItems[idx].liveGateID = nil
            feedItems[idx].updatedAt = now
            if !isDemoMode {
                database.saveFeedItem(feedItems[idx])
            }
            changed = true
        }
        if changed {
            recomputeAttention()
        }
    }

    private func releaseAwaitingMasterGates() {
        for gateID in awaitingMasterByGateID.keys {
            releaseGateNoopIfLive(gateID)
        }
        for gateID in pendingLiveEventsByGateID.keys {
            releaseGateNoopIfLive(gateID)
        }
    }

    private func buildControlStateResponse(include: [String] = []) -> MasterControlResponse {
        let wsList: [[String: Any]] = workstreams.filter { !$0.isArchived }.prefix(12).map { ws in
            var dict: [String: Any] = [
                "id": ws.id,
                "projectName": ws.projectName,
                "status": ws.status.rawValue,
                "title": ws.title,
                "summary": String(ws.summary.prefix(160)),
                "agents": ws.agents.map(\.rawValue),
                "sessionIDs": Array(ws.sessionIDs.suffix(3))
            ]
            if let path = ws.repoPath { dict["repoPath"] = path }
            if let branch = ws.branch { dict["branch"] = branch }
            if let conflict = ws.conflictWarning { dict["conflictWarning"] = conflict }
            if let git = ws.gitSnapshot { dict["gitBadge"] = git.shortBadge }
            return dict
        }

        let liveSessions: [[String: Any]] = (store?.sessions ?? [])
            .filter { !($0.id.hasPrefix("proc-") && $0.status == .idle && ($0.cwd == nil || $0.cwd == "/")) }
            .prefix(15)
            .map { s in
                var dict: [String: Any] = [
                    "id": s.id,
                    "agent": s.agent.rawValue,
                    "status": s.status.rawValue,
                    "projectName": s.projectName
                ]
                if let cwd = s.cwd { dict["cwd"] = cwd }
                if let summary = s.summary { dict["summary"] = String(summary.prefix(120)) }
                if let error = s.errorMessage { dict["error"] = String(error.prefix(200)) }
                return dict
            }

        let pendingList: [[String: Any]] = pendingCards.map { card in
            [
                "id": card.id,
                "projectName": card.projectName,
                "headline": card.headline,
                "eventKind": card.eventKind,
                "liveGateActive": card.liveGateID != nil
            ]
        }

        var root: [String: Any] = [
            "autonomyLevel": autonomyLevel.rawValue,
            "availableAgents": detectedBackends.map(\.rawValue),
            "workstreams": wsList,
            "activeSessions": liveSessions,
            "pendingCards": pendingList
        ]
        // Pulse cannot open files, so it gets these on request. The newest notes are at the end.
        if include.contains("memory") { root["memory"] = String(database.readMemoryText().suffix(30_000)) }
        if include.contains("policy") { root["policy"] = String(database.readPolicyText().suffix(10_000)) }

        let jsonStr: String
        if let data = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            jsonStr = str
        } else {
            jsonStr = "{}"
        }
        return MasterControlResponse(ok: true, status: "executed", message: "ok", approvalId: nil, payloadJSON: jsonStr)
    }

    private func resolveWorkstream(id: String?, cwd: String?, sessionID: String? = nil) -> Workstream? {
        if let id, let exact = workstreams.first(where: { $0.id == id }) {
            return exact
        }
        if let sessionID, !sessionID.isEmpty,
           let bySession = workstreams.first(where: { $0.sessionIDs.contains(sessionID) }) {
            return bySession
        }
        if let cwd, !cwd.isEmpty {
            let norm = URL(fileURLWithPath: (cwd as NSString).expandingTildeInPath).standardizedFileURL.path
            if let byPath = workstreams.first(where: { $0.repoPath == norm }) {
                return byPath
            }
        }
        return nil
    }

    private func linkedSessionHostApp(sessionID: String?) -> String? {
        guard let sessionID, !sessionID.isEmpty else { return nil }
        return store?.sessions.first(where: { $0.id == sessionID })?.hostApp
    }

    private func linkedSessionTranscriptPath(sessionID: String?) -> String? {
        guard let sessionID, !sessionID.isEmpty else { return nil }
        return store?.sessions.first(where: { $0.id == sessionID })?.transcriptPath
    }

    /// The provisional item this card took over from, so a half-written reply can follow it.
    func supersededID(for cardID: String) -> String? {
        peekEvidence[cardID]?.supersedesGateID.map(Self.awaitingMasterAttentionID)
    }

    func cardEvidenceOrigin(for cardID: String) -> String? {
        peekEvidence[cardID]?.origin
    }

    func resolvedTranscriptPath(for card: MasterDecisionCard) -> String? {
        if let path = card.transcriptPath, !path.isEmpty { return path }
        if let path = peekEvidence[card.id]?.transcriptPath, !path.isEmpty { return path }
        return linkedSessionTranscriptPath(sessionID: card.sessionID)
    }

    func resolvedSourceExcerpt(for card: MasterDecisionCard) -> String? {
        if let text = card.sourceExcerpt, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        if let text = peekEvidence[card.id]?.text,
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           text != "未收到事件原文" {
            return text
        }
        return nil
    }

    /// Whether a feed card can be traced back to a session window.
    // MARK: - Session identity (sidebar title & archive state)

    private enum SessionHost { case claude, agy, codex }

    private func sessionHost(sessionID: String, agent: AgentKind?) -> SessionHost {
        if sessionID.hasPrefix("claude-") || sessionID.hasPrefix("local_") { return .claude }
        if sessionID.hasPrefix("agy-") { return .agy }
        if sessionID.hasPrefix("codex-") { return .codex }
        switch agent ?? .claude {
        case .claude: return .claude
        case .agy:    return .agy
        case .codex:  return .codex
        }
    }

    /// The session's own name: the title its host app shows in the sidebar (Claude desktop,
    /// Antigravity). Falls back to `fallback` (the project name) when the host has none.
    func sessionName(sessionID: String?, agent: AgentKind?, fallback: String) -> String {
        guard let sessionID, !sessionID.isEmpty else { return fallback }
        let resolver = SessionMetadataResolver.shared
        switch sessionHost(sessionID: sessionID, agent: agent) {
        case .claude:
            if let uuid = resolver.extractClaudeSessionUUID(sessionID: sessionID, transcriptPath: nil),
               let title = resolver.cachedClaudeDesktopSession(cliSessionID: uuid)?.title,
               !title.isEmpty {
                return title
            }
        case .agy:
            if let convID = resolver.extractAntigravityConversationID(sessionID: sessionID, transcriptPath: nil),
               let title = resolver.resolveAntigravityConversation(conversationID: convID)?.bestTitle,
               !title.isEmpty {
                return title
            }
        case .codex:
            if let threadID = resolver.extractCodexThreadID(sessionID: sessionID, transcriptPath: nil),
               let title = resolver.cachedCodexThread(threadID: threadID)?.bestTitle,
               !title.isEmpty {
                return title
            }
        }
        return fallback
    }

    func sessionName(for card: MasterDecisionCard) -> String {
        sessionName(sessionID: card.sessionID, agent: card.agent, fallback: card.projectName)
    }

    func sessionName(for item: MasterAttentionItem) -> String {
        sessionName(sessionID: item.primarySessionID, agent: item.agent, fallback: item.projectName)
    }

    /// True when the session was archived in its host app (Claude desktop or Codex sidebar). Archived
    /// sessions are finished business: they leave the Master feed and never pop the island.
    func isArchivedSession(sessionID: String?, agent: AgentKind?) -> Bool {
        guard let sessionID, !sessionID.isEmpty else { return false }
        let resolver = SessionMetadataResolver.shared
        switch sessionHost(sessionID: sessionID, agent: agent) {
        case .claude:
            guard let uuid = resolver.extractClaudeSessionUUID(sessionID: sessionID, transcriptPath: nil) else { return false }
            return resolver.cachedClaudeDesktopSession(cliSessionID: uuid)?.isArchived ?? false
        case .codex:
            guard let threadID = resolver.extractCodexThreadID(sessionID: sessionID, transcriptPath: nil) else { return false }
            return resolver.cachedCodexThread(threadID: threadID)?.isArchived ?? false
        case .agy:
            return false
        }
    }

    func isFromArchivedSession(_ card: MasterDecisionCard) -> Bool {
        card.mergeKey != nil && isArchivedSession(sessionID: card.sessionID, agent: card.agent)
    }

    func canFocusSession(for card: MasterDecisionCard) -> Bool {
        card.sessionID != nil || card.workstreamID != nil || card.cwd != nil
    }

    /// Hosts wrap attachments and context around what the user typed. Show only the request.
    static func shownPrompt(_ raw: String?) -> String? {
        SessionMetadataResolver.cleanCodexUserPrompt(raw, limit: 600)
    }

    /// Opens the window of an item Master is still reading. The user takes it from there, so it is settled.
    /// Returns the card that keeps the record, or nil when no window was found and it stays open.
    @discardableResult
    func focusSession(for item: MasterAttentionItem) -> String? {
        guard let gateID = Self.gateID(fromAwaitingAttentionID: item.id), let pending = awaitingMasterByGateID[gateID] else { return nil }
        guard raiseWindow(provisionalCard(pending)) else {
            reportMissingWindow(item.projectName)
            return nil
        }
        return closeAwaiting(item, as: .opened)
    }

    /// Jumps to the card's session window. An open question counts as handled once the window is there.
    @discardableResult
    func focusSession(for card: MasterDecisionCard) -> Bool {
        guard raiseWindow(card) else {
            reportMissingWindow(card.projectName, open: feedItems.contains { $0.id == card.id && $0.state == .pending })
            return false
        }
        dismissCard(card.id, as: .opened)
        return true
    }

    private func reportMissingWindow(_ projectName: String, open: Bool = true) {
        let note = T("未找到 \(projectName) 的可激活窗口", "No window found for \(projectName)")
            + (open ? T("，这项仍然待处理。", ". This is still open.") : "")
        lastBrainNote = note
        store?.flash(note)
    }

    private func focusCardSession(card: MasterDecisionCard) -> Bool {
        if let sid = card.sessionID, let session = store?.sessions.first(where: { $0.id == sid }), store?.focus(session: session) == true {
            return true
        }
        if let wsID = card.workstreamID, let ws = workstreams.first(where: { $0.id == wsID }), focusPrimarySession(for: ws) {
            return true
        }
        if let cwd = card.cwd, let ws = resolveWorkstream(id: nil, cwd: cwd) {
            return focusPrimarySession(for: ws)
        }
        return false
    }

    func buildLocalBriefingFallback() -> String {
        let visible = workstreams.filter { !$0.isArchived }
        if visible.isEmpty {
            return "当前暂无活跃项目。运行任意 Claude / Codex / AGY 会话即可在这里追踪并直接回复。"
        }
        let needs = visible.filter { $0.status == .needsYou || $0.conflictWarning != nil }
        let active = visible.filter { $0.status == .active }
        var lines: [String] = []
        lines.append("当前追踪 \(visible.count) 条工作流（待办 \(pendingCardCount) · 推进中 \(active.count) · 需拍板 \(needs.count)）：")
        for ws in (needs + active + visible).prefix(5) {
            lines.append("· [\(ws.status.label)] \(ws.projectName) / \(ws.title) — \(ws.summary)")
        }
        if !isDemoMode && detectedBackends.isEmpty {
            lines.append("（未检测到本机 CLI 大脑，已使用本地规则生成简报）")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Derived Workstream Metrics

    /// Work that more than one agent is changing right now.
    var conflicts: [Workstream] {
        workstreams.filter { $0.conflictWarning != nil }
    }

    // MARK: - User Actions

    var activeAttention: MasterAttentionItem? {
        attentionItems.first(where: { !$0.isAdvisory })
    }

    /// Blocking items (decision cards / errors / conflicts) that keep the notch wings lit.
    var blockingAttention: [MasterAttentionItem] {
        attentionItems.filter { $0.severity.isBlocking && !$0.isAdvisory && !$0.isTentative }
    }

    func acknowledgeAttention(_ item: MasterAttentionItem) {
        if let id = item.cardID, pendingDeliveries.contains(id) { return }
        acknowledgedAttentionIDs[item.id] = Date()
        if let cardID = item.cardID {
            dismissCard(cardID)
            return
        }
        if closeAwaiting(item) != nil { return }
        if item.severity == .review,
           let idx = workstreams.firstIndex(where: { $0.id == item.workstreamID }),
           workstreams[idx].status == .readyReview {
            workstreams[idx].status = .done
            if var persisted = persistedByID[item.workstreamID] {
                persisted.status = .done
                persistedByID[item.workstreamID] = persisted
            }
            if !isDemoMode { persistAndMirror() }
        }
        recomputeAttention()
    }

    func snoozeAttention(_ item: MasterAttentionItem, minutes: Int = 15) {
        if let cardID = item.cardID {
            clearCardLiveGate(cardID)
        } else if item.isAwaitingMaster, let gateID = Self.gateID(fromAwaitingAttentionID: item.id) {
            releaseGateNoopIfLive(gateID)
        }
        snoozedUntilByWorkstream[item.workstreamID] = Date().addingTimeInterval(TimeInterval(minutes * 60))
        recomputeAttention()
    }

    /// Opens the item's window. That settles it, unless no window was found.
    func focus(attention item: MasterAttentionItem) {
        if let card = item.cardID.flatMap({ id in feedItems.first { $0.id == id } }) {
            focusSession(for: card)
            return
        }
        if item.isAwaitingMaster {
            focusSession(for: item)
            return
        }
        var focused = false
        if let sid = item.primarySessionID,
           let session = store?.sessions.first(where: { $0.id == sid }) {
            focused = store?.focus(session: session) ?? false
        }
        if !focused, let ws = workstreams.first(where: { $0.id == item.workstreamID }) {
            focused = focusPrimarySession(for: ws)
        }
        if focused { acknowledgeAttention(item) } else { reportMissingWindow(item.projectName) }
    }

    func markWorkstreamDone(_ workstream: Workstream) {
        guard var target = persistedByID[workstream.id] ?? workstreams.first(where: { $0.id == workstream.id }) else {
            return
        }
        target.status = .done
        target.attentionReason = nil
        target.updatedAt = Date()
        if !isDemoMode {
            persistedByID[target.id] = target
            logActivity(workstreamID: target.id, kind: "done", message: "已标记完成：[\(target.projectName)] \(target.title)")
        }
        if let idx = workstreams.firstIndex(where: { $0.id == target.id }) {
            workstreams[idx] = target
        }
        workstreams = sortWorkstreams(workstreams)
        if !isDemoMode { persistAndMirror() }
        recomputeAttention()
    }

    func archiveWorkstream(_ workstream: Workstream) {
        if !isDemoMode {
            if var existing = persistedByID[workstream.id] {
                existing.isArchived = true
                existing.conflictWarning = nil
                existing.attentionReason = nil
                existing.updatedAt = Date()
                persistedByID[workstream.id] = existing
                database.saveWorkstreams([existing])
            }
            logActivity(workstreamID: workstream.id, kind: "system", message: "归档工作流：[\(workstream.projectName)] \(workstream.title)")
        }
        workstreams.removeAll { $0.id == workstream.id }
        if !isDemoMode { persistAndMirror() }
        recomputeAttention()
    }

    private func normalizePersistedProjectNames() {
        let targets = persistedByID.values.filter { !$0.isArchived }
        guard !targets.isEmpty else { return }
        let inspector = gitInspector
        bgQueue.async { [weak self] in
            var resolved: [String: String] = [:]
            var resolvedTitles: [String: String] = [:]
            var resolvedSummaries: [String: String] = [:]
            var byPath: [String: String] = [:]
            let resolver = SessionMetadataResolver.shared
            resolver.warmCodexCacheIfNeeded()

            for ws in targets {
                let name: String
                if let path = ws.repoPath, !path.isEmpty {
                    if let cached = byPath[path] {
                        name = cached
                    } else {
                        name = inspector.repoName(forPath: path)
                        byPath[path] = name
                    }
                } else {
                    name = ProjectNaming.displayName(ws.projectName)
                }
                if name != ws.projectName { resolved[ws.id] = name }

                let needsTitleRepair = !ws.isCustomTitle && Self.isPlaceholderSessionTitle(ws.title)
                let needsSummaryRepair = Self.isPlaceholderSessionSummary(ws.summary)
                if needsTitleRepair || needsSummaryRepair {
                    for sid in ws.sessionIDs.reversed() {
                        guard sid.hasPrefix("codex-"),
                              let threadID = resolver.extractCodexThreadID(sessionID: sid, transcriptPath: nil),
                              let best = resolver.resolveCodexThread(threadID: threadID)?.bestTitle,
                              !best.isEmpty else {
                            continue
                        }
                        if needsTitleRepair {
                            let clipped = best.count > 34 ? String(best.prefix(33)) + "…" : best
                            resolvedTitles[ws.id] = clipped
                        }
                        if needsSummaryRepair {
                            resolvedSummaries[ws.id] = best
                        }
                        break
                    }
                }
            }
            guard !resolved.isEmpty || !resolvedTitles.isEmpty || !resolvedSummaries.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self, !self.isDemoMode else { return }
                for (id, name) in resolved {
                    self.persistedByID[id]?.projectName = name
                }
                for (id, title) in resolvedTitles {
                    self.persistedByID[id]?.title = title
                }
                for (id, summary) in resolvedSummaries {
                    self.persistedByID[id]?.summary = summary
                }
                self.workstreams = self.sortWorkstreams(Array(self.persistedByID.values).filter { self.isOnBoard($0) })
                self.persistAndMirror()
            }
        }
    }

    private func isOnBoard(_ ws: Workstream, now: Date = Date()) -> Bool {
        if ws.isArchived { return false }
        if ProjectNaming.isSystemTempPath(ws.repoPath) { return false }
        guard ws.status == .done else { return true }
        if now.timeIntervalSince(ws.updatedAt) > Self.doneBoardTTL { return false }
        if let cleared = boardClearedAt, ws.updatedAt <= cleared { return false }
        return true
    }

    func syncNow() {
        guard !isDemoMode, !isSyncing, let store else { return }
        isSyncing = true
        gitInspector.invalidateCache()
        store.refreshNow { [weak self] in
            guard let self else { return }
            guard let store = self.store else {
                self.isSyncing = false
                return
            }
            self.ingest(sessions: store.sessions, sync: true)
        }
    }

    func linkedSessions(for workstream: Workstream) -> [AgentSession] {
        guard let store else { return [] }
        let idSet = Set(workstream.sessionIDs)
        return store.sessions.filter { idSet.contains($0.id) }
    }

    func focusPrimarySession(for workstream: Workstream) -> Bool {
        guard let store else { return false }
        let linked = linkedSessions(for: workstream)
        return store.focus(workstream: workstream, liveSessions: linked)
    }

    func openBoardMarkdown() {
        database.writeBoardMarkdown(workstreams: workstreams)
        NSWorkspace.shared.open(database.boardURL)
    }

    func openPolicyMarkdown() {
        NSWorkspace.shared.open(database.policyURL)
    }

    func openMemoryMarkdown() {
        NSWorkspace.shared.open(database.memoryURL)
    }

    // MARK: - Core Ingestion & Deterministic Workstream Grouping

    private func ingest(sessions: [AgentSession], sync: Bool = false) {
        guard !isDemoMode else {
            if sync { isSyncing = false }
            return
        }

        let inspector = self.gitInspector
        let uniqueCWDs = Array(Set(sessions.compactMap(\.cwd).filter { !$0.isEmpty }))
        let openRepoPaths: [String] = sync
            ? Array(Set(persistedByID.values
                .filter { !$0.isArchived && $0.status != .done }
                .compactMap(\.repoPath)))
            : []

        bgQueue.async { [weak self] in
            var gitByCWD: [String: GitSnapshot] = [:]
            for cwd in uniqueCWDs {
                if let snap = inspector.inspect(path: cwd) {
                    gitByCWD[cwd] = snap
                }
            }
            var repoState: [String: RepoState] = [:]
            for path in openRepoPaths {
                if !FileManager.default.fileExists(atPath: path) {
                    repoState[path] = .missing
                } else if let snap = inspector.inspect(path: path) {
                    repoState[path] = .git(snap)
                }
            }

            Task { @MainActor [weak self] in
                self?.reconcileWorkstreams(
                    sessions: sessions,
                    gitByCWD: gitByCWD,
                    sync: sync ? SyncContext(repoState: repoState) : nil
                )
            }
        }
    }

    private enum RepoState {
        case missing
        case git(GitSnapshot)
    }

    private struct SyncContext {
        let repoState: [String: RepoState]
    }

    private func reconcileWorkstreams(sessions: [AgentSession], gitByCWD: [String: GitSnapshot], sync: SyncContext? = nil) {
        guard !isDemoMode else {
            if sync != nil { isSyncing = false }
            return
        }
        let now = Date()
        let boardBefore = Set(workstreams.map(\.id))

        struct GroupBucket {
            let id: String
            let projectKey: String
            let projectName: String
            let repoPath: String?
            let branch: String?
            let gitSnapshot: GitSnapshot?
            var sessions: [AgentSession]
        }

        var buckets: [String: GroupBucket] = [:]
        var bucketOrder: [String] = []

        for session in sessions {
            let gitSnap = session.cwd.flatMap { gitByCWD[$0] }
            let projectKey: String
            let projectName: String
            let repoPath: String?

            if let git = gitSnap {
                projectKey = git.repoRoot
                projectName = git.repoName
                repoPath = git.repoRoot
            } else if let cwd = session.cwd, !cwd.isEmpty {
                let norm = URL(fileURLWithPath: cwd).standardizedFileURL.path
                projectKey = norm
                projectName = ProjectNaming.name(forPath: norm)
                repoPath = norm
            } else {
                projectKey = "agent:\(session.projectName.lowercased())"
                projectName = ProjectNaming.displayName(session.projectName)
                repoPath = nil
            }

            let branchKey = gitSnap?.branch ?? "workspace"
            let wsID = stableWorkstreamID(projectKey: projectKey, branch: branchKey)

            if buckets[wsID] == nil {
                buckets[wsID] = GroupBucket(
                    id: wsID,
                    projectKey: projectKey,
                    projectName: projectName,
                    repoPath: repoPath,
                    branch: gitSnap?.branch,
                    gitSnapshot: gitSnap,
                    sessions: [session]
                )
                bucketOrder.append(wsID)
            } else {
                buckets[wsID]?.sessions.append(session)
            }
        }

        var updatedMap = persistedByID
        var activeIDsThisPass = Set<String>()

        for wsID in bucketOrder {
            guard let bucket = buckets[wsID] else { continue }
            activeIDsThisPass.insert(wsID)

            let existing = updatedMap[wsID]
            if let archived = existing, archived.isArchived {
                let known = Set(archived.sessionIDs)
                if bucket.sessions.allSatisfy({ known.contains($0.id) }) {
                    continue
                }
            }

            let linkedIDs = orderedUnique((existing?.sessionIDs ?? []) + bucket.sessions.map(\.id))
            let agents = orderedUniqueAgents((existing?.agents ?? []) + bucket.sessions.map(\.agent))

            let liveActiveHookSessions = bucket.sessions.filter { $0.source == .hook && $0.status.isActive }
            let distinctActiveAgents = Set(liveActiveHookSessions.map(\.agent))
            var conflictWarning: String? = nil
            if distinctActiveAgents.count >= 2 {
                let names = orderedUniqueAgents(liveActiveHookSessions.map(\.agent))
                    .map(\.displayName)
                    .joined(separator: " + ")
                conflictWarning = "\(names) 正在同时修改 \(bucket.projectName) (\(bucket.branch ?? "同目录"))"
            }

            let waitingSession = bucket.sessions.first(where: { $0.status == .waiting })
            let errorSession = bucket.sessions.first(where: { $0.status == .error })
            let hasActive = bucket.sessions.contains(where: { $0.status.isActive })
            let hasRecentDone = bucket.sessions.contains(where: { $0.status == .done && now.timeIntervalSince($0.updatedAt) < 1800 })
            let latestUpdate = bucket.sessions.map(\.updatedAt).max() ?? now

            var computedStatus: WorkstreamStatus
            var attentionReason: String? = existing?.attentionReason

            if let w = waitingSession {
                computedStatus = .needsYou
                attentionReason = "\(w.agent.displayName) 等待确认：\(w.displaySubtitle)"
            } else if let err = errorSession {
                computedStatus = .needsYou
                attentionReason = "\(err.agent.displayName) 执行报错：\(err.displaySubtitle)"
            } else if hasActive {
                computedStatus = .active
                if conflictWarning == nil {
                    attentionReason = nil
                }
            } else if hasRecentDone {
                if existing?.status == .done, let oldUpdated = existing?.updatedAt, latestUpdate <= oldUpdated.addingTimeInterval(5) {
                    computedStatus = .done
                } else {
                    computedStatus = .readyReview
                    attentionReason = nil
                }
            } else if let git = bucket.gitSnapshot, git.isDirty, now.timeIntervalSince(latestUpdate) > 1800 {
                computedStatus = .stalled
                attentionReason = "有 \(git.dirtyFileCount) 个未提交改动已闲置超过 30 分钟"
            } else {
                computedStatus = existing?.status == .done ? .done : .active
                if !hasActive && computedStatus == .active {
                    computedStatus = (bucket.gitSnapshot?.isDirty == true) ? .readyReview : .done
                }
            }

            let heuristicTitle = deriveHeuristicTitle(existing: existing, bucketSessions: bucket.sessions, projectName: bucket.projectName, branch: bucket.branch)
            let heuristicSummary = deriveHeuristicSummary(existing: existing, bucketSessions: bucket.sessions, git: bucket.gitSnapshot)

            let ws = Workstream(
                id: wsID,
                projectKey: bucket.projectKey,
                projectName: bucket.projectName,
                repoPath: bucket.repoPath,
                branch: bucket.branch,
                title: (existing?.isCustomTitle == true) ? (existing?.title ?? heuristicTitle) : heuristicTitle,
                status: computedStatus,
                summary: heuristicSummary,
                nextAction: defaultNextAction(status: computedStatus, git: bucket.gitSnapshot),
                recommendation: existing?.recommendation,
                attentionReason: attentionReason,
                conflictWarning: conflictWarning,
                gitSnapshot: bucket.gitSnapshot ?? existing?.gitSnapshot,
                sessionIDs: linkedIDs,
                agents: agents,
                createdAt: existing?.createdAt ?? (bucket.sessions.map(\.startedAt).min() ?? now),
                updatedAt: max(existing?.updatedAt ?? .distantPast, latestUpdate),
                lastFoldedAt: existing?.lastFoldedAt,
                isCustomTitle: existing?.isCustomTitle ?? false,
                isArchived: false
            )

            if conflictWarning != nil && existing?.conflictWarning == nil {
                logActivity(workstreamID: wsID, kind: "conflict", message: conflictWarning!)
            }

            updatedMap[wsID] = ws
        }

        for (wsID, var ws) in updatedMap where !activeIDsThisPass.contains(wsID) && !ws.isArchived {
            let age = now.timeIntervalSince(ws.updatedAt)
            if ws.status == .done { continue }

            if let sync, let path = ws.repoPath, let state = sync.repoState[path] {
                switch state {
                case .missing:
                    ws.status = .done
                    ws.attentionReason = nil
                    ws.conflictWarning = nil
                    ws.updatedAt = now
                    updatedMap[wsID] = ws
                    continue
                case .git(let git):
                    ws.gitSnapshot = git
                    ws.projectName = git.repoName
                    if ws.status == .stalled && !git.isDirty {
                        ws.status = .done
                        ws.attentionReason = nil
                        ws.updatedAt = now
                    }
                    updatedMap[wsID] = ws
                }
            }

            if ws.status == .needsYou && (sync != nil || age > Self.orphanNeedsYouTTL) {
                let dirty = ws.gitSnapshot?.isDirty == true
                ws.status = dirty ? .stalled : .done
                ws.attentionReason = dirty ? "未提交改动 (\(ws.gitSnapshot?.dirtyFileCount ?? 0) 文件) 尚未收尾" : nil
                ws.conflictWarning = nil
                if sync != nil { ws.updatedAt = now }
                updatedMap[wsID] = ws
                continue
            }

            if ws.status == .active && age > 300 {
                if let git = ws.gitSnapshot, git.isDirty {
                    ws.status = age > 1800 ? .stalled : .readyReview
                    if ws.status == .stalled {
                        ws.attentionReason = "未提交改动 (\(git.dirtyFileCount) 文件) 尚未收尾"
                    }
                } else {
                    ws.status = .done
                }
                ws.conflictWarning = nil
                updatedMap[wsID] = ws
            }
        }

        let previous = persistedByID
        persistedByID = updatedMap
        if sync != nil {
            boardClearedAt = Date()
        }
        let visible = sortWorkstreams(Array(updatedMap.values).filter { self.isOnBoard($0) })

        if workstreams != visible {
            workstreams = visible
            if sync == nil {
                // A session update should not re-encode the entire archived history.
                let changed = updatedMap.values.filter { previous[$0.id] != $0 }
                if !changed.isEmpty { database.saveWorkstreams(changed) }
                database.writeBoardMarkdown(workstreams: visible)
            }
        }
        if sync != nil {
            persistAndMirror()
        }

        _ = expirePendingForContinuedSessions(sessions: sessions)
        recomputeAttention()

        if sync != nil {
            isSyncing = false
            let cleared = boardBefore.subtracting(visible.map(\.id)).count
            let message = cleared > 0 ? "已同步 · 清理 \(cleared) 项" : "已同步 · 无变化"
            store?.flash(message)
            logActivity(workstreamID: nil, kind: "system", message: message)
        }
    }

    // MARK: - Master Attention Decision (Drives Notch Island Peek & Wings)

    private func recomputeAttention() {
        let now = Date()
        var candidates: [MasterAttentionItem] = []
        var coveredSessionIDs = Set<String>()
        // Pending cards without a live gate (e.g. a closed peek) only cover the session state they
        // were raised for. A later waiting/error update of that session is a new episode and must
        // still surface, or one closed card would silence the session for good.
        var cardCoveredAt = closedAt

        // 1. Highest priority: Pending Master Decision Cards (with 1-click options)
        for card in pendingCards {
            let wsKey = card.workstreamID ?? card.id
            if let snoozeUntil = snoozedUntilByWorkstream[wsKey], snoozeUntil > now {
                continue
            }
            let fp = "card:\(card.id)"
            if let sid = card.sessionID, !sid.isEmpty {
                if card.liveGateID != nil {
                    coveredSessionIDs.insert(sid)
                } else {
                    cardCoveredAt[sid] = max(cardCoveredAt[sid] ?? card.createdAt, card.createdAt)
                }
            }
            let sev: AttentionSeverity = (card.eventKind == "error") ? .error : .decision
            let supersedesGateID = peekEvidence[card.id]?.supersedesGateID ?? card.liveGateID
            candidates.append(MasterAttentionItem(
                id: fp,
                workstreamID: wsKey,
                projectName: card.projectName,
                title: card.headline,
                reason: card.headline,
                recommendation: card.detail,
                severity: sev,
                primarySessionID: card.sessionID,
                createdAt: card.createdAt,
                eventCreatedAt: card.eventCreatedAt ?? card.createdAt,
                agent: card.agent,
                hostApp: card.hostApp ?? linkedSessionHostApp(sessionID: card.sessionID),
                isAdvisory: false,
                cardID: card.id,
                options: Array(card.options.prefix(3)),
                liveGateActive: card.liveGateID != nil,
                directReplyViaVisibleChat: replyDeliveryMode != .silentHook,
                evidence: peekEvidence[card.id]?.text ?? card.sourceExcerpt,
                evidenceOrigin: peekEvidence[card.id]?.origin,
                masterAdvice: peekEvidence[card.id]?.advice,
                supersedesID: supersedesGateID.map(Self.awaitingMasterAttentionID),
                transcriptPath: peekEvidence[card.id]?.transcriptPath ?? card.transcriptPath ?? linkedSessionTranscriptPath(sessionID: card.sessionID)
            ))
        }

        // 1b. Stop/Error events still waiting on the Master brain: pop now, swap in the card when it lands.
        for pending in awaitingMasterByGateID.values.sorted(by: { $0.event.createdAt > $1.event.createdAt }) {
            let event = pending.event
            if isArchivedSession(sessionID: event.sessionID, agent: event.agent) {
                coveredSessionIDs.insert(event.sessionID)
                continue
            }
            let fp = Self.awaitingMasterAttentionID(event.gateID)
            let wsKey = pending.workstreamID ?? fp
            if let snoozeUntil = snoozedUntilByWorkstream[wsKey], snoozeUntil > now {
                continue
            }
            if !event.sessionID.isEmpty {
                coveredSessionIDs.insert(event.sessionID)
            }
            candidates.append(MasterAttentionItem(
                id: fp,
                workstreamID: wsKey,
                projectName: event.projectName,
                title: pending.headline,
                reason: pending.headline,
                recommendation: pending.detail,
                severity: event.eventKind == "error" ? .error : .decision,
                primarySessionID: event.sessionID.isEmpty ? nil : event.sessionID,
                createdAt: event.createdAt,
                eventCreatedAt: event.createdAt,
                agent: event.agent,
                hostApp: linkedSessionHostApp(sessionID: event.sessionID),
                isAdvisory: false,
                cardID: nil,
                options: [
                    MasterActionOption(
                        // Stable ID: the item is rebuilt on every recompute and must stay Equatable.
                        id: "\(fp):focus",
                        label: event.eventKind == "question" ? T("去终端回答", "Answer in the session") : T("去终端看", "Open the session"),
                        kind: .focus,
                        isRecommended: true,
                        requiredLevel: 0,
                        targetAgent: event.agent,
                        targetCWD: event.cwd,
                        targetSessionID: event.sessionID.isEmpty ? nil : event.sessionID
                    )
                ],
                liveGateActive: event.holdsBlockingGate && triageEngine.isGateLive(event.gateID),
                directReplyViaVisibleChat: replyDeliveryMode != .silentHook,
                isAwaitingMaster: true,
                isTentative: pending.isTentative,
                evidence: event.sourceExcerpt,
                transcriptPath: event.transcriptPath ?? linkedSessionTranscriptPath(sessionID: event.sessionID)
            ))
        }

        // 2. Live waiting/errored sessions (not already covered by a decision card) & conflicts
        for ws in workstreams where !ws.isArchived && ws.status != .done {
            if let snoozeUntil = snoozedUntilByWorkstream[ws.id], snoozeUntil > now {
                continue
            }

            let linked = linkedSessions(for: ws)
            let poppable = linked.filter { session in
                if coveredSessionIDs.contains(session.id) { return false }
                if let cardAt = cardCoveredAt[session.id],
                   session.updatedAt <= cardAt.addingTimeInterval(Self.cardCoverageGrace) {
                    return false
                }
                return !isArchivedSession(sessionID: session.id, agent: session.agent)
            }
            let waiting = poppable.filter { $0.status == .waiting }
            let errored = poppable.filter { $0.status == .error }

            for session in waiting {
                let singleSelectAGYQuestion: NativePromptQuestion? = {
                    guard session.agent == .agy,
                          let qs = session.nativeQuestions,
                          qs.count == 1,
                          let first = qs.first,
                          !first.isMultiSelect,
                          !first.options.isEmpty else {
                        return nil
                    }
                    return first
                }()
                let nativeOptions: [MasterActionOption] = singleSelectAGYQuestion.map { q in
                    q.options.enumerated().map { idx, raw in
                        let recommended = AntigravityQuestionMatcher.isRecommended(raw)
                        let display = AntigravityQuestionMatcher.stripRecommendedPrefix(raw)
                        return MasterActionOption(
                            id: "native:\(session.id):\(idx)",
                            label: display.isEmpty ? raw : display,
                            kind: .reply,
                            isRecommended: recommended,
                            requiredLevel: 0,
                            replyText: raw,
                            targetAgent: .agy,
                            targetCWD: session.cwd,
                            targetSessionID: session.id
                        )
                    }
                } ?? []
                let isInteractiveNative = !nativeOptions.isEmpty
                let waitingEvidence: String? = {
                    if let q = singleSelectAGYQuestion, !q.question.isEmpty {
                        return TriageEngine.formatExcerpt(label: "原生提问", text: q.question)
                    }
                    if let q = session.questionExcerpt, !q.isEmpty {
                        return TriageEngine.formatExcerpt(label: "原生提问", text: q)
                    }
                    return session.toolDetail.map { TriageEngine.formatExcerpt(label: "工具参数摘录", text: $0) }
                }()
                candidates.append(MasterAttentionItem(
                    id: "decision:\(session.id)",
                    workstreamID: ws.id,
                    projectName: ws.projectName,
                    title: singleSelectAGYQuestion?.question.isEmpty == false
                        ? singleSelectAGYQuestion!.question
                        : (session.questionExcerpt != nil ? (session.toolDetail ?? ws.title) : ws.title),
                    reason: session.displaySubtitle,
                    recommendation: ws.recommendation,
                    severity: .decision,
                    primarySessionID: session.id,
                    createdAt: session.updatedAt,
                    agent: session.agent,
                    hostApp: session.hostApp,
                    options: nativeOptions,
                    directReplyViaVisibleChat: isInteractiveNative,
                    isNativeQuestion: isInteractiveNative,
                    evidence: waitingEvidence,
                    transcriptPath: session.transcriptPath
                ))
            }

            for session in errored where now.timeIntervalSince(session.updatedAt) < 600 {
                candidates.append(MasterAttentionItem(
                    id: "error:\(session.id)",
                    workstreamID: ws.id,
                    projectName: ws.projectName,
                    title: ws.title,
                    reason: session.displaySubtitle,
                    recommendation: ws.recommendation,
                    severity: .error,
                    primarySessionID: session.id,
                    createdAt: session.updatedAt,
                    agent: session.agent,
                    hostApp: session.hostApp,
                    evidence: session.errorMessage.map { TriageEngine.formatExcerpt(label: "错误片段", text: $0) },
                    transcriptPath: session.transcriptPath
                ))
            }

            if let conflict = ws.conflictWarning {
                candidates.append(MasterAttentionItem(
                    id: "conflict:\(ws.id)",
                    workstreamID: ws.id,
                    projectName: ws.projectName,
                    title: ws.title,
                    reason: conflict,
                    recommendation: "建议暂停其中一个 Agent，或切到独立 worktree",
                    severity: .conflict,
                    primarySessionID: linked.first(where: { $0.status.isActive })?.id,
                    createdAt: ws.updatedAt,
                    agent: linked.first(where: { $0.status.isActive })?.agent
                ))
            }
        }

        let currentIDs = Set(candidates.map(\.id))
        for id in currentIDs {
            attentionLastSeen[id] = now
        }
        attentionLastSeen = attentionLastSeen.filter { now.timeIntervalSince($0.value) < 30 }
        acknowledgedAttentionIDs = acknowledgedAttentionIDs.filter { key, _ in
            if currentIDs.contains(key) { return true }
            let isEpisodic = key.hasPrefix("decision:") || key.hasPrefix("error:") || key.hasPrefix("card:")
            return !isEpisodic && attentionLastSeen[key] != nil
        }
        snoozedUntilByWorkstream = snoozedUntilByWorkstream.filter { $0.value > now }

        // Ignoring the provisional item also ignores the Master card that replaces it.
        for item in candidates {
            if let sup = item.supersedesID, let ackedAt = acknowledgedAttentionIDs[sup],
               acknowledgedAttentionIDs[item.id] == nil {
                acknowledgedAttentionIDs[item.id] = ackedAt
            }
        }

        let visible = candidates
            .filter { acknowledgedAttentionIDs[$0.id] == nil }
            .sorted { lhs, rhs in
                let lhsCard = lhs.cardID != nil || lhs.isAwaitingMaster
                let rhsCard = rhs.cardID != nil || rhs.isAwaitingMaster
                if lhsCard != rhsCard { return lhsCard }
                if lhs.severity.priority != rhs.severity.priority {
                    return lhs.severity.priority < rhs.severity.priority
                }
                return lhs.createdAt > rhs.createdAt
            }

        if attentionItems != visible {
            attentionItems = visible
        }
    }

    /// A gate-less pending card still covers session updates landing this soon after it (the same
    /// prompt's follow-up notification), so the card and a `decision:` item don't both pop.
    static let cardCoverageGrace: TimeInterval = 15

    static func awaitingMasterAttentionID(_ gateID: String) -> String {
        "gate:\(gateID)"
    }

    static func gateID(fromAwaitingAttentionID id: String) -> String? {
        guard id.hasPrefix("gate:") else { return nil }
        let gateID = String(id.dropFirst("gate:".count))
        return gateID.isEmpty ? nil : gateID
    }

    struct AwaitingMasterPeek {
        let event: TriageEngine.LiveSessionEvent
        let workstreamID: String?
        let headline: String
        let detail: String?
        let isTentative: Bool
    }

    static let minimumReviewTurnDuration: TimeInterval = 20

    // MARK: - Helpers

    private func persistAndMirror() {
        let all = Array(persistedByID.values)
        database.saveWorkstreams(all)
        database.writeBoardMarkdown(workstreams: workstreams)
    }

    private func logActivity(workstreamID: String?, kind: String, message: String) {
        let entry = MasterActivityEntry(
            id: UUID().uuidString,
            workstreamID: workstreamID,
            kind: kind,
            message: message,
            createdAt: Date()
        )
        activityLog.insert(entry, at: 0)
        if activityLog.count > 80 {
            activityLog = Array(activityLog.prefix(80))
        }
        database.appendActivity(entry)
    }

    private func sortWorkstreams(_ list: [Workstream]) -> [Workstream] {
        list.sorted { lhs, rhs in
            let lConflict = lhs.conflictWarning != nil ? 0 : 1
            let rConflict = rhs.conflictWarning != nil ? 0 : 1
            if lConflict != rConflict { return lConflict < rConflict }
            if lhs.status.sortRank != rhs.status.sortRank {
                return lhs.status.sortRank < rhs.status.sortRank
            }
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.id < rhs.id
        }
    }

    private func stableWorkstreamID(projectKey: String, branch: String) -> String {
        let raw = "\(projectKey)|\(branch)"
        var hash: UInt64 = 14695981039346656037
        for byte in raw.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return String(format: "ws-%016llx", hash)
    }

    nonisolated private static func isPlaceholderSessionTitle(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty
            || trimmed == "Codex session"
            || trimmed.hasPrefix("Claude session ")
            || trimmed.hasPrefix("CLI session")
            || trimmed.hasPrefix("Conversation ")
    }

    nonisolated private static func isPlaceholderSessionSummary(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return isPlaceholderSessionTitle(trimmed)
            || trimmed.hasSuffix("：Codex session")
            || trimmed.hasSuffix(": Codex session")
    }

    private func deriveHeuristicTitle(existing: Workstream?, bucketSessions: [AgentSession], projectName: String, branch: String?) -> String {
        if let existing, !existing.title.isEmpty, existing.title != projectName,
           !Self.isPlaceholderSessionTitle(existing.title) {
            return existing.title
        }
        if let summary = bucketSessions.compactMap(\.summary).first(where: { !Self.isPlaceholderSessionTitle($0) }) {
            let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.count > 34 ? String(trimmed.prefix(33)) + "…" : trimmed
        }
        if let branch, !branch.isEmpty, branch != "main" && branch != "master" {
            return "\(projectName) · \(branch)"
        }
        return "\(projectName) 工作流"
    }

    private func deriveHeuristicSummary(existing: Workstream?, bucketSessions: [AgentSession], git: GitSnapshot?) -> String {
        if let waiting = bucketSessions.first(where: { $0.status == .waiting }) {
            return "\(waiting.agent.displayName) 等待确认：\(waiting.displaySubtitle)"
        }
        if let err = bucketSessions.first(where: { $0.status == .error }) {
            return "\(err.agent.displayName) 遇到错误：\(err.displaySubtitle)"
        }
        if let active = bucketSessions.first(where: { $0.status.isActive }) {
            return "\(active.agent.displayName) 正在处理：\(active.displaySubtitle)"
        }
        if let latest = bucketSessions.first, let summary = latest.summary, !summary.isEmpty {
            return summary
        }
        if let git, git.isDirty {
            return "分支 \(git.branch) 有 \(git.dirtyFileCount) 处未提交改动"
        }
        return existing?.summary ?? "工作流已纳管"
    }

    private func defaultNextAction(status: WorkstreamStatus, git: GitSnapshot?) -> String? {
        switch status {
        case .needsYou:    return "定位到对应会话并确认下一步"
        case .readyReview: return git?.isDirty == true ? "检查未提交改动并决定是否提交" : "验收结果并标记完成"
        case .stalled:     return "确认是否继续推进或归档清理"
        case .active:      return nil
        case .done:        return nil
        }
    }

    private func orderedUnique(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in items where !seen.contains(item) {
            seen.insert(item)
            result.append(item)
        }
        return result
    }

    private func orderedUniqueAgents(_ items: [AgentKind]) -> [AgentKind] {
        var seen = Set<AgentKind>()
        var result: [AgentKind] = []
        for item in items where !seen.contains(item) {
            seen.insert(item)
            result.append(item)
        }
        return result
    }

    // MARK: - Demo Mode Workstreams & Interactive Decision Feed

    private func applyDemoWorkstreams(sessions: [AgentSession]) {
        let now = Date()
        let demoList: [Workstream] = [
            Workstream(
                id: "demo-ws-1",
                projectKey: "/Users/demo/workspace/demo-apps/sample-lib",
                projectName: "sample-lib",
                repoPath: "/Users/demo/workspace/demo-apps/sample-lib",
                branch: "feat/vfs-mount",
                title: "重构虚拟文件系统挂载层",
                status: .needsYou,
                summary: "Claude 询问缓存与索引存储方案：复用 SQLite 加字段还是拆独立 JSON",
                nextAction: "选择存储方案并让 Claude 继续实现",
                recommendation: "复用 SQLite 加字段迁移更轻量",
                attentionReason: "Claude 正在等待方案选择",
                conflictWarning: nil,
                gitSnapshot: GitSnapshot(
                    repoRoot: "/Users/demo/workspace/demo-apps/sample-lib",
                    repoName: "sample-lib",
                    branch: "feat/vfs-mount",
                    dirtyFileCount: 6,
                    stagedCount: 2,
                    unstagedCount: 4,
                    untrackedCount: 0,
                    lastCommitSubject: "feat: split mount registry",
                    inspectedAt: now
                ),
                sessionIDs: ["demo-claude"],
                agents: [.claude],
                createdAt: now.addingTimeInterval(-1800),
                updatedAt: now,
                lastFoldedAt: now.addingTimeInterval(-12),
                isCustomTitle: false,
                isArchived: false
            ),
            Workstream(
                id: "demo-ws-2",
                projectKey: "/Users/demo/workspace/demo-apps/agent-pulse",
                projectName: "agent-pulse",
                repoPath: "/Users/demo/workspace/demo-apps/agent-pulse",
                branch: "main",
                title: "升级 Master 永续决策流",
                status: .active,
                summary: "AGY 正在构建单永续对话与灵动岛快捷选项卡片",
                nextAction: nil,
                recommendation: nil,
                attentionReason: nil,
                conflictWarning: nil,
                gitSnapshot: GitSnapshot(
                    repoRoot: "/Users/demo/workspace/demo-apps/agent-pulse",
                    repoName: "agent-pulse",
                    branch: "main",
                    dirtyFileCount: 5,
                    stagedCount: 0,
                    unstagedCount: 5,
                    untrackedCount: 0,
                    lastCommitSubject: "feat: daily rolling master brain",
                    inspectedAt: now
                ),
                sessionIDs: ["demo-agy"],
                agents: [.agy],
                createdAt: now.addingTimeInterval(-900),
                updatedAt: now.addingTimeInterval(-2),
                lastFoldedAt: now.addingTimeInterval(-20),
                isCustomTitle: false,
                isArchived: false
            ),
            Workstream(
                id: "demo-ws-3",
                projectKey: "/Users/demo/workspace/demo-apps/sample-docs",
                projectName: "sample-docs",
                repoPath: "/Users/demo/workspace/demo-apps/sample-docs",
                branch: "feat/fts-index",
                title: "Markdown 全文检索索引",
                status: .readyReview,
                summary: "Codex 已完成 FTS5 索引器并跑通全量测试，等待验收",
                nextAction: "查看 3 个文件改动后合并到 main",
                recommendation: "单测已通过，可以直接验收合并",
                attentionReason: nil,
                conflictWarning: nil,
                gitSnapshot: GitSnapshot(
                    repoRoot: "/Users/demo/workspace/demo-apps/sample-docs",
                    repoName: "sample-docs",
                    branch: "feat/fts-index",
                    dirtyFileCount: 3,
                    stagedCount: 3,
                    unstagedCount: 0,
                    untrackedCount: 0,
                    lastCommitSubject: "chore: add fts5 migration",
                    inspectedAt: now
                ),
                sessionIDs: ["demo-codex"],
                agents: [.codex],
                createdAt: now.addingTimeInterval(-3600),
                updatedAt: now.addingTimeInterval(-35),
                lastFoldedAt: now.addingTimeInterval(-30),
                isCustomTitle: false,
                isArchived: false
            )
        ]

        self.workstreams = sortWorkstreams(demoList)

        let demoPendingExcerpt = """
        回复原文片段
        ## 挂载缓存状态落盘方案对比

        目前 `mount-cache` 的运行时状态包含 `mount_id`、`mount_point`、`last_sync_at` 与 `dirty_blocks` 四个核心字段。在实现断点恢复前，需要决定它的持久化存储方式：

        ### 方案 A：复用现有 SQLite 增加迁移字段（推荐）
        - **原子性保证**：与现有元数据表共享同一个事务，崩溃恢复时不会出现状态与索引不一致。
        - **迁移成本低**：只需新增 `004_add_mount_cache_state.sql`，无需额外的文件锁管理。
        - **查询方便**：后续排查挂载异常时可直接用一条 SQL 联查。

        ```sql
        ALTER TABLE mounts ADD COLUMN cache_state TEXT DEFAULT 'clean';
        ALTER TABLE mounts ADD COLUMN last_sync_at INTEGER;
        ```

        ### 方案 B：拆分为独立 JSON 状态文件
        - 人工打开目录就能直接查看当前 JSON 内容，本地调试直观。
        - 需要自行维护原子写（`tmp + rename`）以及并发读写锁，跨进程同步复杂度略高。

        你倾向用哪种方案？确认后我就直接补迁移并跑 `cargo test` 验证。
        """

        self.feedItems = [
            MasterDecisionCard(
                id: "demo-card-yesterday",
                createdAt: now.addingTimeInterval(-86_400),
                updatedAt: now.addingTimeInterval(-86_400),
                sessionID: "demo-codex-yesterday",
                agent: .codex,
                projectName: "sample-docs",
                eventKind: "stop",
                headline: "Codex 完成全文索引的触发器迁移",
                state: .resolved,
                sourceExcerpt: "已完成 FTS5 索引触发器迁移，`pytest` 全部通过。"
            ),
            MasterDecisionCard(
                id: "demo-card-resolved",
                createdAt: now.addingTimeInterval(-240),
                updatedAt: now.addingTimeInterval(-220),
                sessionID: "demo-codex",
                workstreamID: "demo-ws-3",
                agent: .codex,
                projectName: "sample-docs",
                eventKind: "stop",
                headline: "Codex 询问是否补充 FTS5 增量重建单测",
                state: .resolved,
                chosenOptionLabel: "补充并运行测试",
                cwd: "/Users/demo/workspace/demo-apps/sample-docs",
                sourceExcerpt: "回复原文片段\n已完成 FTS5 索引触发器迁移，目前只跑了全量建索引测试。要不要我再补一组增量更新/删除后的重建单测并跑完 `pytest`？"
            ),
            MasterDecisionCard(
                id: "demo-card-auto",
                createdAt: now.addingTimeInterval(-90),
                updatedAt: now.addingTimeInterval(-90),
                sessionID: "demo-agy",
                workstreamID: "demo-ws-2",
                agent: .agy,
                projectName: "agent-pulse",
                eventKind: "stop",
                headline: "已回复 AGY：运行 swift build 验证改动",
                detail: "请直接运行 swift build -c release 验证无报错后汇报。",
                state: .autoHandled,
                canRevert: true,
                cwd: "/Users/demo/workspace/demo-apps/agent-pulse",
                sourceExcerpt: "回复原文片段\n已经完成了灵动岛面板的几何与 hover 动画调整，代码改动在 `NotchIslandPanel.swift` 和 `PeekReadingView.swift`。需要我顺便跑一下 `swift build -c release` 验证吗？"
            ),
            MasterDecisionCard(
                id: "demo-card-pending",
                createdAt: now.addingTimeInterval(-10),
                updatedAt: now.addingTimeInterval(-10),
                sessionID: "demo-claude",
                workstreamID: "demo-ws-1",
                agent: .claude,
                projectName: "sample-lib",
                eventKind: "question",
                headline: "挂载缓存状态放 SQLite，还是拆成独立 JSON？",
                detail: "复用 SQLite 加字段只需 1 次迁移且读写原子；拆 JSON 调试直观但需额外锁。",
                state: .pending,
                options: [
                    MasterActionOption(
                        id: "demo-opt-1",
                        label: "复用 SQLite 加字段",
                        kind: .reply,
                        isRecommended: true,
                        requiredLevel: 3,
                        replyText: "选方案 A：复用现有 SQLite 增加字段迁移，写完后跑 cargo test。",
                        rationale: "与元数据表共用一个事务，崩溃后状态和索引不会对不上。",
                        effect: "新增一份迁移文件并跑测试，不提交。"
                    ),
                    MasterActionOption(
                        id: "demo-opt-2",
                        label: "拆独立文件",
                        kind: .reply,
                        isRecommended: false,
                        requiredLevel: 3,
                        replyText: "选方案 B：拆成独立 JSON 文件并加文件锁保护。",
                        rationale: "打开目录就能看状态，但要自己维护原子写和文件锁。",
                        effect: "新增状态文件和文件锁，改动读写路径。"
                    ),
                    MasterActionOption(
                        id: "demo-opt-3",
                        label: "去终端",
                        kind: .focus,
                        isRecommended: false,
                        requiredLevel: 0
                    )
                ],
                liveGateID: "demo-live-gate",
                cwd: "/Users/demo/workspace/demo-apps/sample-lib",
                sourceExcerpt: demoPendingExcerpt,
                userPrompt: "给挂载缓存加上断点恢复，先定好状态存在哪里。",
                facts: CardFacts(title: "两种方案", rows: [
                    .init(label: "SQLite", value: "新增 1 份迁移，和元数据表共用事务。"),
                    .init(label: "JSON", value: "可直接打开查看，需要自己维护原子写和锁。"),
                    .init(label: "测试", value: "尚未运行。")
                ]),
                advice: "复用 SQLite。只需 1 次迁移且读写原子，拆 JSON 要额外维护文件锁。"
            )
        ] + Self.demoQueue(now: now)

        peekEvidence["demo-card-pending"] = (
            text: demoPendingExcerpt,
            origin: T("Master 建议 · 自动门槛 L3，当前 L2", "Pulse suggests · automatic from L3, now L2"),
            advice: "复用 SQLite。只需 1 次迁移且读写原子，拆 JSON 要额外维护文件锁。",
            supersedesGateID: "demo-live-gate",
            transcriptPath: nil
        )

        self.recomputeAttention()
    }

    /// Two more made-up questions, so the demo shows a queue and not a single card.
    private static func demoQueue(now: Date) -> [MasterDecisionCard] {
        [
            MasterDecisionCard(
                id: "demo-card-export", createdAt: now.addingTimeInterval(-60), updatedAt: now.addingTimeInterval(-60),
                sessionID: "demo-atlas", agent: .claude, projectName: "Atlas", eventKind: "stop",
                headline: "导出预览有两处问题，修完要提交吗？", state: .pending,
                options: [
                    MasterActionOption(id: "demo-export-1", label: "先修好让我看", kind: .reply, isRecommended: true, requiredLevel: 4,
                                       replyText: "请在本地修复周报的分页和附件链接问题，重新生成预览给我对比。保留原始文件，不要提交。",
                                       rationale: "只改本地文件，方便比较前后两份周报。", effect: "本地修复并生成预览，不提交。"),
                    MasterActionOption(id: "demo-export-2", label: "修复并提交", kind: .reply, requiredLevel: 4,
                                       replyText: "请修复周报的分页和附件链接问题，补上两条回归测试，通过后提交到当前分支。",
                                       rationale: "少一次确认，但提交前看不到新版预览。", effect: "通过两条回归测试后提交到当前分支。"),
                    MasterActionOption(id: "demo-export-3", label: "只列出问题", kind: .reply, requiredLevel: 4,
                                       replyText: "请保留当前文件，只列出这两处问题和复现步骤。",
                                       rationale: "改动为零，之后还要再安排一次修复。", effect: "保留当前文件，附上复现步骤。")
                ],
                sourceExcerpt: "回复原文片段\n长标题把日期挤到了下一页。带空格的附件名还会造成链接失效，正文内容没有丢失。",
                userPrompt: "看一下周报导出的预览。",
                facts: CardFacts(title: "预览结果", rows: [
                    .init(label: "第 2 页", value: "标题超过两行时，日期和标题分开了。"),
                    .init(label: "第 4 页", value: "附件名称中的空格没有转义。")
                ]),
                advice: "先看修复后的预览。只改本地文件，方便比较前后两份周报。"
            ),
            MasterDecisionCard(
                id: "demo-card-reading", createdAt: now.addingTimeInterval(-120), updatedAt: now.addingTimeInterval(-120),
                sessionID: "demo-reader", agent: .codex, projectName: "Atlas", eventKind: "stop",
                headline: "离线阅读进度以哪一端为准？", state: .pending,
                options: [
                    MasterActionOption(id: "demo-reading-1", label: "取读得更远的位置", kind: .reply, isRecommended: true, requiredLevel: 4,
                                       replyText: "同步时取两端读得更远的位置，两端的书签都保留。",
                                       rationale: "不会让人倒回去重读，书签也不丢。", effect: "修改同步规则并保留两端书签，不提交。"),
                    MasterActionOption(id: "demo-reading-2", label: "每次都问我", kind: .reply, requiredLevel: 4,
                                       replyText: "两端位置不同时，弹出提示让用户选择。",
                                       rationale: "最准确，但每次换设备都要多点一下。", effect: "新增一个选择提示，不提交。")
                ],
                sourceExcerpt: "回复原文片段\n手机离线时读到了第 12 页，电脑停在第 7 页。两端都有新书签，不能直接用时间更晚的一端覆盖。",
                userPrompt: "换设备后进度回到旧位置，看看为什么。",
                facts: CardFacts(title: "同步前", rows: [
                    .init(label: "手机", value: "第 12 页，新增 2 个书签。"),
                    .init(label: "电脑", value: "第 7 页，新增 1 个书签。")
                ]),
                advice: "取读得更远的位置，并合并两端书签。"
            )
        ]
    }
}
