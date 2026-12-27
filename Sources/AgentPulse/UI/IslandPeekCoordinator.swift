import AppKit
import Combine
import Foundation

/// Decides *when* the island pops, how long it stays, and what the compact notch wings show.
///
/// Rules, in order:
/// 1. Blocking only: approvals, stopped errors, sustained cross-agent conflicts, and turns that just
///    ended. Until Master says whether an ended turn needs the user, it pops without a sound and
///    stays out of the wings and the decision queue.
/// 2. Launch baseline: whatever was already pending before launch (or during startup) is shown
///    quietly in the wings, never as a burst of pops.
/// 3. Settle: a signal must hold steady for `severity.settleDelay` before popping. Stop/Master
///    events use a shorter `stopPeekSettleDelay` (measured from `eventCreatedAt`, default 1.5s) so
///    host UI streaming finishes before the island pops, while Master analyzes in parallel; if
///    Master finishes later, its card replaces the provisional item in place (`supersedesID`).
/// 4. Context: if the session's host app is already frontmost, skip auto-popping and keep the
///    quiet indicator in the notch wings instead. Live gates and Master cards are exempt: hosts like
///    the Claude desktop app or an IDE run many sessions in one app, so "the app is frontmost" does
///    not mean you are looking at that session (`bypassesFrontmostCheck`).
/// 5. Anti-spam: each item pops at most once per episode with per-severity re-pop cooldowns.
/// 6. Auto-dismiss: an open peek folds back into the notch after `autoDismissDelay` (default 3s),
///    pausing while the pointer hovers over it, the panel has keyboard focus (typing a reply), or
///    voice input is active. While Master is still reading it waits up to `awaitingDismissDelay` for
///    the options, which then get the usual 3s. If that runs out, the card pops once more when it is
///    ready. A peek the user closed never comes back. It also closes
///    immediately on user action (×, option, opening the board) or when resolved elsewhere.
///    Idle wings expand on hover (short delay) or click; that lives in `NotchIslandController`.
@MainActor
final class IslandPeekCoordinator {
    private let presenter: IslandPresenter
    private let store: StateStore
    private let engine: WorkstreamEngine

    var isIslandVisible: () -> Bool = { true }
    var isPanelKey: () -> Bool = { false }
    var isReaderKey: () -> Bool = { false }
    static let defaultAutoDismissDelay: TimeInterval = 3
    var autoDismissDelay: TimeInterval = defaultAutoDismissDelay
    var awaitingDismissDelay: TimeInterval = 20
    static let defaultStopPeekSettleDelay: TimeInterval = 1.5
    var stopPeekSettleDelay: TimeInterval = defaultStopPeekSettleDelay

    private var peekedIDs: [String: Date] = [:]
    private var cooldownUntil: [String: Date] = [:]
    /// When a peeked item left the attention list; see `episodeGap`.
    private var goneSince: [String: Date] = [:]
    /// Peeks that timed out before Master gave any options.
    private var timedOutWaiting = Set<String>()
    private static let episodeGap: TimeInterval = 30
    private var cooldownRetryTask: DispatchWorkItem?
    private let launchedAt = Date()
    private static let launchBaselineWindow: TimeInterval = 8
    private var hasBaselined = false

    private var settleTask: DispatchWorkItem?
    private var settleCandidateID: String?
    private var queueTask: DispatchWorkItem?
    private var foldTask: DispatchWorkItem?
    private var autoDismissTask: DispatchWorkItem?

    private var expandedAt: Date?
    private var cancellables = Set<AnyCancellable>()

    init(presenter: IslandPresenter, store: StateStore, engine: WorkstreamEngine) {
        self.presenter = presenter
        self.store = store
        self.engine = engine
        observe()
    }

    // MARK: - Observation

    private func observe() {
        engine.$attentionItems
            .receive(on: DispatchQueue.main)
            .sink { [weak self] items in self?.attentionChanged(items) }
            .store(in: &cancellables)

        store.$sessions
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshCompact() }
            .store(in: &cancellables)

        presenter.$showLiveActivity
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshCompact() }
            .store(in: &cancellables)

        presenter.$quietMode
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] quiet in
                guard let self else { return }
                if quiet {
                    self.cancelSettle()
                } else {
                    self.evaluate()
                }
            }
            .store(in: &cancellables)

        presenter.$isHovering
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.interactionChanged() }
            .store(in: &cancellables)

        presenter.$isHoveringReader
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.interactionChanged() }
            .store(in: &cancellables)

        VoiceInputController.shared.$activeTarget
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.interactionChanged() }
            .store(in: &cancellables)
    }

    private var poppableItems: [MasterAttentionItem] {
        engine.attentionItems.filter { !$0.isAdvisory && $0.severity.shouldAutoPop }
    }

    private func attentionChanged(_ all: [MasterAttentionItem]) {
        let items = all.filter { !$0.isAdvisory && $0.severity.shouldAutoPop }
        let now = Date()
        let ids = Set(items.map(\.id))

        // Episode tracking. Some IDs recur per session (`decision:<sid>`, `error:<sid>`), so an item
        // that left the list and comes back after `episodeGap` is a new episode and may pop again,
        // even if the user closed its previous peek. Short flickers keep the "already peeked" mark.
        for id in ids {
            if let gone = goneSince.removeValue(forKey: id), now.timeIntervalSince(gone) >= Self.episodeGap {
                peekedIDs.removeValue(forKey: id)
            }
        }
        for id in peekedIDs.keys where !ids.contains(id) && goneSince[id] == nil {
            goneSince[id] = now
        }
        for (id, gone) in goneSince where now.timeIntervalSince(gone) >= Self.episodeGap {
            goneSince.removeValue(forKey: id)
            peekedIDs.removeValue(forKey: id)
        }
        cooldownUntil = cooldownUntil.filter { $0.value > now }

        // A Master card that replaces a provisional "awaiting Master" item is the same episode:
        // if that item already popped (or was closed), the card must not pop a second time.
        for item in items {
            guard let sup = item.supersedesID, peekedIDs[item.id] == nil, !timedOutWaiting.contains(sup) else { continue }
            if let peekedAt = peekedIDs[sup] { peekedIDs[item.id] = peekedAt }
            if let until = cooldownUntil[sup] { cooldownUntil[item.id] = until }
        }

        // Launch baseline: what was already pending before/at launch is not news. Also covers a
        // slow first reconcile (many repos to inspect) landing after the time window.
        let sinceLaunch = now.timeIntervalSince(launchedAt)
        let inLaunchWindow = sinceLaunch < Self.launchBaselineWindow
            || (!hasBaselined && !items.isEmpty && sinceLaunch < 25)
        for item in items {
            // Newly fired Stop/Master events and native questions after launch should pop right away
            if (item.liveGateActive || item.isAwaitingMaster || item.cardID != nil || item.severity == .decision) && item.createdAt >= launchedAt {
                continue
            }
            if inLaunchWindow || item.createdAt < launchedAt {
                peekedIDs[item.id] = now
            }
        }
        if !items.isEmpty { hasBaselined = true }

        if presenter.phase == .peek, let current = presenter.peekItem {
            if let fresh = items.first(where: { $0.id == current.id }) {
                cancelFold()
                if fresh != current { presenter.peekItem = fresh }
            } else if let replacement = items.first(where: { $0.supersedesID == current.id }) {
                // The Master finished thinking: swap its card into the open peek in place.
                cancelFold()
                peekedIDs[replacement.id] = now
                presenter.peekItem = replacement
                if current.isTentative { store.playAlertSound(replacement.severity.soundName) }
                scheduleAutoDismiss()
            } else if shouldPauseAutoDismiss, let settled = engine.settledAttention(current) {
                // Nothing to decide, but the user is reading or typing here. Close once they are done.
                cancelFold()
                if settled != current { presenter.peekItem = settled }
            } else if foldTask == nil {
                // Resolved elsewhere (answered in the terminal, conversation continued): fold away promptly.
                AppLogger.shared.info(
                    "Peek auto-closed (resolved/continued): id=\(current.id) session=\"\(engine.sessionName(for: current))\"",
                    category: "island"
                )
                endPeek(after: 0.35)
            }
        }

        refreshCompact()
        evaluate()
    }

    // MARK: - Compact wings

    func refreshCompact() {
        let blocking = engine.blockingAttention
        let unseenBlocking = blocking.filter { peekedIDs[$0.id] == nil }
        let running = store.sessions
            .filter { $0.status.isActive }
            .sorted { $0.updatedAt > $1.updatedAt }
        let next = Self.resolveCompactSignal(
            unseenBlocking: unseenBlocking,
            allBlocking: blocking,
            running: running
        )
        if presenter.compact != next {
            presenter.compact = next
        }
    }

    /// Priority for the collapsed notch wings:
    /// 1. Unseen blocking alerts (brand-new confirmations/errors not yet peeked or seen).
    /// 2. Live activity of running sessions (so an already-seen pending card never blocks live progress).
    /// 3. Seen blocking alerts when nothing is actively running.
    /// 4. Idle resident state.
    static func resolveCompactSignal(
        unseenBlocking: [MasterAttentionItem],
        allBlocking: [MasterAttentionItem],
        running: [AgentSession]
    ) -> CompactSignal {
        if let top = unseenBlocking.first {
            return .alert(
                severity: top.severity,
                count: unseenBlocking.count,
                agent: top.agent,
                label: top.severity.compactLabel
            )
        }
        if let latest = running.first {
            let activeAgents = AgentKind.allCases.filter { kind in
                running.contains { $0.agent == kind }
            }
            return .activity(
                running: running.count,
                agent: latest.agent,
                agents: activeAgents,
                label: compactActivityLabel(latest)
            )
        }
        if let top = allBlocking.first {
            return .alert(
                severity: top.severity,
                count: allBlocking.count,
                agent: top.agent,
                label: top.severity.compactLabel
            )
        }
        return .activity(running: 0, agent: nil, agents: [], label: nil)
    }

    /// What the most recently active session is doing: prefers the agent's own latest
    /// intermediate output from the current turn, falling back to current tool or status label.
    static func compactActivityLabel(_ session: AgentSession) -> String {
        if let live = session.liveActivityText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !live.isEmpty {
            return live
        }
        guard session.status == .tool,
              let raw = session.currentTool?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return session.status.displayLabel
        }
        // MCP tools arrive as `mcp__<server>__<tool>`; the tool part is what's readable.
        if raw.hasPrefix("mcp__"), let tool = raw.components(separatedBy: "__").last, !tool.isEmpty {
            return tool
        }
        return raw
    }

    // MARK: - Auto-peek scheduling

    func evaluate() {
        guard isIslandVisible(), presenter.phase == .idle, !presenter.quietMode else {
            cancelSettle()
            return
        }

        let now = Date()
        var chosen: MasterAttentionItem?
        var earliestCooldownEnd: Date?
        for item in poppableItems where peekedIDs[item.id] == nil {
            if let until = cooldownUntil[item.id], until > now {
                earliestCooldownEnd = min(earliestCooldownEnd ?? until, until)
                continue
            }
            if !Self.bypassesFrontmostCheck(item), store.isHostFrontmost(item.hostApp, agent: item.agent) {
                // You're already looking at that app; keep the quiet wing indicator without popping.
                peekedIDs[item.id] = now
                continue
            }
            chosen = item
            break
        }

        guard let item = chosen else {
            cancelSettle()
            // Nothing else re-runs evaluation when a cooldown lapses; check again at that moment.
            if let end = earliestCooldownEnd { scheduleCooldownRetry(at: end) }
            return
        }
        if settleCandidateID == item.id { return }

        cancelSettle()
        settleCandidateID = item.id

        let delay = settleDelay(for: item, now: now)

        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.settleCandidateID = nil
            guard self.isIslandVisible(),
                  self.presenter.phase == .idle,
                  !self.presenter.quietMode,
                  self.peekedIDs[item.id] == nil,
                  let fresh = self.poppableItems.first(where: { $0.id == item.id }) else {
                self.evaluate()
                return
            }
            if !Self.bypassesFrontmostCheck(fresh), self.store.isHostFrontmost(fresh.hostApp, agent: fresh.agent) {
                self.peekedIDs[fresh.id] = Date()
                self.evaluate()
                return
            }
            self.showPeek(fresh)
        }
        settleTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
    }

    /// Stop/Master items wait `stopPeekSettleDelay` measured from `eventCreatedAt` so host UI
    /// streaming finishes rendering before popping, without double-delaying once Master responds.
    func settleDelay(for item: MasterAttentionItem, now: Date = Date()) -> TimeInterval {
        if item.liveGateActive || item.isAwaitingMaster || item.cardID != nil {
            let origin = item.eventCreatedAt ?? item.createdAt
            let elapsed = max(0, now.timeIntervalSince(origin))
            return max(0, stopPeekSettleDelay - elapsed)
        }
        return item.severity.settleDelay
    }

    /// A parked live gate, its provisional item, a Master decision card, or a native question/approval
    /// that waited past its settle window always pops, even when the session's host app is frontmost:
    /// one app (Antigravity, Claude desktop, an IDE, a tabbed terminal) hosts many sessions, so being
    /// in that app says nothing about whether you can see this one.
    private static func bypassesFrontmostCheck(_ item: MasterAttentionItem) -> Bool {
        item.liveGateActive || item.isAwaitingMaster || item.cardID != nil || item.severity == .decision
    }

    private func scheduleCooldownRetry(at date: Date) {
        cooldownRetryTask?.cancel()
        let task = DispatchWorkItem { [weak self] in
            self?.cooldownRetryTask = nil
            self?.evaluate()
        }
        cooldownRetryTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.1, date.timeIntervalSinceNow + 0.05), execute: task)
    }

    private func cancelSettle() {
        settleTask?.cancel()
        settleTask = nil
        settleCandidateID = nil
    }

    // MARK: - Peek lifecycle

    func showPeek(_ item: MasterAttentionItem) {
        cancelSettle()
        cancelFold()
        cancelAutoDismiss()
        queueTask?.cancel()
        let now = Date()
        peekedIDs[item.id] = now
        if item.severity.rePopCooldown > 0 {
            cooldownUntil[item.id] = now.addingTimeInterval(item.severity.rePopCooldown)
        }
        presenter.peekItem = item
        presenter.phase = .peek
        AppLogger.shared.info(
            "Peek shown: id=\(item.id) session=\"\(engine.sessionName(for: item))\" replyBox=\(item.acceptsReply)",
            category: "island"
        )

        if !item.isTentative { store.playAlertSound(item.severity.soundName) }
        scheduleAutoDismiss()
    }

    func interactionChanged() {
        guard presenter.phase == .peek else {
            cancelAutoDismiss()
            return
        }
        if shouldPauseAutoDismiss {
            cancelAutoDismiss()
        } else if autoDismissTask == nil {
            scheduleAutoDismiss()
        }
    }

    private var shouldPauseAutoDismiss: Bool {
        guard presenter.phase == .peek, let item = presenter.peekItem else { return true }
        return presenter.isHovering
            || presenter.isHoveringReader
            || isPanelKey()
            || isReaderKey()
            || VoiceInputController.shared.isActive(item.voiceTarget)
    }

    private func scheduleAutoDismiss() {
        cancelAutoDismiss()
        guard presenter.phase == .peek, autoDismissDelay > 0, !shouldPauseAutoDismiss else { return }
        let itemID = presenter.peekItem?.id
        let delay = presenter.peekItem?.isAwaitingMaster == true ? awaitingDismissDelay : autoDismissDelay
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.autoDismissTask = nil
            guard self.presenter.phase == .peek,
                  self.presenter.peekItem?.id == itemID,
                  !self.shouldPauseAutoDismiss else { return }
            if let current = self.presenter.peekItem {
                if current.isAwaitingMaster { self.timedOutWaiting.insert(current.id) }
                AppLogger.shared.info(
                    "Peek auto-closed (timeout): id=\(current.id) session=\"\(self.engine.sessionName(for: current))\"",
                    category: "island"
                )
            }
            self.foldPeek()
        }
        autoDismissTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
    }

    private func cancelAutoDismiss() {
        autoDismissTask?.cancel()
        autoDismissTask = nil
    }

    /// Folds the peek back into the notch and advances to the next blocking item.
    func endPeek(after delay: TimeInterval = 0) {
        cancelFold()
        cancelAutoDismiss()
        if delay > 0 {
            let task = DispatchWorkItem { [weak self] in
                self?.foldTask = nil
                self?.foldPeek()
            }
            foldTask = task
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
        } else {
            foldPeek()
        }
    }

    private func cancelFold() {
        foldTask?.cancel()
        foldTask = nil
    }

    private func foldPeek() {
        cancelAutoDismiss()
        guard presenter.phase == .peek else { return }
        presenter.phase = .idle
        refreshCompact()
        scheduleQueueAdvance()
    }

    private func scheduleQueueAdvance() {
        queueTask?.cancel()
        let task = DispatchWorkItem { [weak self] in self?.evaluate() }
        queueTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: task)
    }

    // MARK: - Expand / collapse hooks

    func didExpand() {
        cancelSettle()
        cancelFold()
        cancelAutoDismiss()
        queueTask?.cancel()
        expandedAt = Date()
    }

    func didCollapse() {
        // If the board was open long enough to read, treat what it showed as seen.
        if let opened = expandedAt, Date().timeIntervalSince(opened) > 1.5 {
            let now = Date()
            for item in poppableItems { peekedIDs[item.id] = now }
            timedOutWaiting.removeAll()
        }
        expandedAt = nil
        refreshCompact()
        scheduleQueueAdvance()
    }

    // MARK: - Peek actions

    func perform(_ action: PeekAction, on item: MasterAttentionItem) {
        switch action {
        case .executeOption(let option):
            endPeek()
            if let cardID = item.cardID {
                engine.executeOption(option, onCardID: cardID)
            } else if item.isNativeQuestion {
                engine.answerNativeQuestion(option: option, item: item)
            } else if option.kind == .focus {
                engine.focus(attention: item)
            }
        case .open:
            endPeek()
            engine.focus(attention: item)
        case .snooze:
            engine.snoozeAttention(item, minutes: 15)
            endPeek()
        case .dismiss:
            engine.acknowledgeAttention(item)
            endPeek()
        case .close:
            endPeek()
        case .reply(let text):
            endPeek()
            engine.replyToAttention(text, item: item)
        }
    }
}

enum PeekAction {
    case executeOption(MasterActionOption)
    /// Typed reply sent straight to the item's session.
    case reply(String)
    case open
    case snooze
    case dismiss
    case close
}
