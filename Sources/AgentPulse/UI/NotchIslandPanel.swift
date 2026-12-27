import AppKit
import Carbon
import Combine
import QuartzCore
import SwiftUI

/// `NSHostingView` subclass that accepts click-through on the very first mouse down even while
/// the panel is not yet the key window (e.g. opened via hover or while Settings is focused).
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Borderless panel sized to the visible island so clicks outside its frame reach other apps.
final class NotchIslandPanel: NSPanel {
    private struct Resize {
        let start: NSRect
        let target: NSRect
        let startedAt: CFTimeInterval
    }

    private var resize: Resize?
    private var resizeDisplayLink: CADisplayLink?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Route standard Edit shortcuts (`⌘C/V/X/A/Z`) to `NSApp.mainMenu` even when this
    /// `.nonactivatingPanel` became key on click without activating the whole application.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) {
            return true
        }
        if event.type == .keyDown,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command),
           NSApp.mainMenu?.performKeyEquivalent(with: event) == true {
            return true
        }
        return false
    }

    /// Relinquishes key-window status at the WindowServer level while keeping the island visible.
    func relinquishKeyWindow() {
        guard isKeyWindow else { return }
        if isVisible {
            orderOut(nil)
            orderFrontRegardless()
        } else {
            resignKey()
        }
    }

    func resize(to target: NSRect, on screen: NSScreen, animated: Bool) {
        if animated, resize?.target == target { return }
        stopResize()

        guard animated, isVisible || !target.isEmpty else {
            applyFrame(target)
            return
        }

        if !isVisible {
            applyFrame(NSRect(x: target.midX - 0.5, y: target.maxY - 1, width: 1, height: 1))
        }
        guard frame != target else { return }
        resize = Resize(start: frame, target: target, startedAt: CACurrentMediaTime())
        let link = screen.displayLink(target: self, selector: #selector(advanceResize(_:)))
        resizeDisplayLink = link
        link.add(to: .main, forMode: .common)
    }

    func hideIsland() {
        stopResize()
        orderOut(nil)
    }

    @objc private func advanceResize(_ link: CADisplayLink) {
        guard let resize else { return }
        let spring = Motion.morphSpring
        let elapsed = max(0, link.targetTimestamp - resize.startedAt)
        if elapsed >= spring.settlingDuration {
            stopResize()
            applyFrame(resize.target)
            return
        }

        let progress = CGFloat(spring.value(target: 1.0, time: elapsed))
        let width = max(1, resize.start.width + (resize.target.width - resize.start.width) * progress)
        let height = max(1, resize.start.height + (resize.target.height - resize.start.height) * progress)
        let centerX = resize.start.midX + (resize.target.midX - resize.start.midX) * progress
        let top = resize.start.maxY + (resize.target.maxY - resize.start.maxY) * progress
        applyFrame(NSRect(x: centerX - width / 2, y: top - height, width: width, height: height))
    }

    private func stopResize() {
        resizeDisplayLink?.invalidate()
        resizeDisplayLink = nil
        resize = nil
    }

    private func applyFrame(_ target: NSRect) {
        guard !target.isEmpty else {
            orderOut(nil)
            return
        }
        if frame != target {
            setFrame(target, display: true)
        }
        if !isVisible {
            orderFrontRegardless()
        }
    }
}

@MainActor
final class NotchIslandController: NSObject {
    private let store: StateStore
    private let engine: WorkstreamEngine
    let presenter = IslandPresenter()
    let desk: FocusDesk
    /// Opens the standalone settings window; wired by the app delegate.
    var onOpenSettings: ((SettingsSection?) -> Void)?

    private var panel: NotchIslandPanel?
    private var readingPanel: PeekReadingPanel?
    private let readingTranscriptReader = TranscriptTailReader()
    private var cancellables = Set<AnyCancellable>()
    private var globalMouseMonitor: Any?
    private var localKeyMonitor: Any?
    private var swipeMonitor: Any?
    private var swipeDistance: CGSize?
    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyHandlerRef: EventHandlerRef?
    private var peekCoordinator: IslandPeekCoordinator!
    /// The app that was frontmost before the command center took focus; restored on collapse.
    private var previousFrontApp: NSRunningApplication?
    /// Pending hover-to-expand; cancelled if the pointer leaves before it fires.
    private var hoverExpandTask: DispatchWorkItem?
    /// Set when the island folds back to idle under the pointer (e.g. after pressing collapse), so
    /// it doesn't immediately re-open; cleared once the pointer leaves the island.
    private var hoverExpandSuppressed = false
    private static let hoverExpandDelay: TimeInterval = 0.25
    /// The board was opened by hovering and hasn't been clicked into yet: it folds when the pointer
    /// leaves. Clicking inside (the panel becoming key) pins it, after which only a manual close works.
    private var openedByHover = false
    private var hoverCloseTask: DispatchWorkItem?
    /// Grace period so brushing past the edge doesn't fold the board.
    private static let hoverCloseDelay: TimeInterval = 0.35
    /// Side reading window opened when hovering the peek popup.
    private var readingOpenTask: DispatchWorkItem?
    private var readingCloseTask: DispatchWorkItem?
    /// Target ID for which the user manually closed the reading window, so hovering back over the
    /// same peek card / feed row won't immediately pop it open again.
    private var readingDismissedTargetID: String?
    private static let readingOpenDelay: TimeInterval = 0.18
    private static let readingCloseDelay: TimeInterval = 0.35

    private(set) var isVisible: Bool = true

    init(store: StateStore, engine: WorkstreamEngine) {
        self.store = store
        self.engine = engine
        desk = FocusDesk(engine: engine)
        super.init()
        desk.onOpenWindow = { [weak self] in self?.collapse(restoreFocus: false) }

        peekCoordinator = IslandPeekCoordinator(presenter: presenter, store: store, engine: engine)
        peekCoordinator.isIslandVisible = { [weak self] in self?.isVisible ?? false }
        peekCoordinator.isPanelKey = { [weak self] in self?.panel?.isKeyWindow ?? false }
        peekCoordinator.isReaderKey = { [weak self] in self?.readingPanel?.isKeyWindow ?? false }
        createPanel()
        createReadingPanel()
        observeState()
        installMonitors()
        registerGlobalHotKey()
        show()
    }

    deinit {
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = swipeMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
        }
        if let hotKeyHandlerRef {
            RemoveEventHandler(hotKeyHandlerRef)
        }
    }

    // MARK: - Public Controls

    func show() {
        isVisible = true
        store.islandHandlesAlerts = true
        peekCoordinator.refreshCompact()
        updatePanel(animated: false)
        peekCoordinator.evaluate()
    }

    func hide() {
        cancelHoverExpand()
        cancelHoverClose()
        presenter.hoveredFeedSource = nil
        hideReadingWindow(animated: false)
        readingDismissedTargetID = nil
        isVisible = false
        store.islandHandlesAlerts = false
        collapse()
        peekCoordinator.endPeek()
        presenter.phase = .idle
        presenter.isHovering = false
        presenter.isHoveringReader = false
        PointerCursorController.shared.reset()
        panel?.hideIsland()
    }

    func toggleVisibility() {
        if isVisible {
            hide()
        } else {
            show()
        }
    }

    func toggleExpanded() {
        if !isVisible {
            show()
        }
        if presenter.phase == .expanded {
            collapse()
        } else {
            expand()
        }
    }

    /// - Parameter activate: take keyboard focus. Hover-expand passes `false` so resting the pointer
    ///   on the island never steals focus from the app you're typing in; clicking inside then focuses it.
    func expand(tab: IslandTab? = nil, activate: Bool = true) {
        cancelHoverExpand()
        cancelHoverClose()
        presenter.hoveredFeedSource = nil
        hideReadingWindow(animated: false)
        readingDismissedTargetID = nil
        openedByHover = false
        if !isVisible { show() }
        if let tab {
            presenter.selectedTab = tab
        } else if presenter.phase != .expanded, presenter.prefersFocus {
            presenter.selectedTab = desk.queue.items.isEmpty && desk.queue.page == .decide ? .inbox : .focus
        }
        if activate, presenter.phase != .expanded {
            let front = NSWorkspace.shared.frontmostApplication
            if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                previousFrontApp = front
            }
        }
        store.refreshNow()
        peekCoordinator.didExpand()
        presenter.phase = .expanded
        updatePanel()
        guard activate else { return }
        panel?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Hover to expand

    private func hoverChanged(_ hovering: Bool) {
        if presenter.phase == .peek {
            if hovering {
                cancelReadingClose()
                scheduleReadingOpen()
            } else {
                cancelReadingOpen()
                scheduleReadingClose()
            }
            return
        }

        guard hovering else {
            hoverExpandSuppressed = false
            cancelHoverExpand()
            if presenter.phase == .expanded, presenter.hoveredFeedSource != nil {
                presenter.hoveredFeedSource = nil
            }
            scheduleHoverClose()
            return
        }
        cancelHoverClose()
        guard isVisible, presenter.phase == .idle, !hoverExpandSuppressed else { return }
        cancelHoverExpand()
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.isVisible, self.presenter.isHovering,
                  self.presenter.phase == .idle else { return }
            self.expand(activate: false)
            self.openedByHover = true
        }
        hoverExpandTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hoverExpandDelay, execute: task)
    }

    // MARK: - Hover Reading Window (side full-body reader for peek popups & Master feed)

    private var activeReadingSourceID: String? {
        guard isVisible else { return nil }
        switch presenter.phase {
        case .peek:
            return presenter.peekItem.map { "peek:\($0.id)" }
        case .expanded:
            guard presenter.selectedTab == .inbox else { return nil }
            return presenter.hoveredFeedSource?.targetID
        case .idle:
            return nil
        }
    }

    private func resolveActiveReadingTarget() -> PeekReadingTarget? {
        guard isVisible else { return nil }
        switch presenter.phase {
        case .peek:
            guard let item = presenter.peekItem else { return nil }
            return PeekReadingTarget.from(
                item: item,
                sessionName: engine.sessionName(for: item),
                transcriptReader: readingTranscriptReader
            )
        case .expanded:
            guard presenter.selectedTab == .inbox, let source = presenter.hoveredFeedSource else { return nil }
            switch source {
            case .card(let card):
                return PeekReadingTarget.from(
                    card: card,
                    sessionName: engine.sessionName(for: card),
                    evidence: engine.resolvedSourceExcerpt(for: card),
                    evidenceOrigin: engine.cardEvidenceOrigin(for: card.id),
                    transcriptPath: engine.resolvedTranscriptPath(for: card),
                    transcriptReader: readingTranscriptReader
                )
            case .session(let session):
                let name = engine.sessionName(sessionID: session.id, agent: session.agent, fallback: session.projectName)
                return PeekReadingTarget.from(
                    session: session,
                    sessionName: name,
                    transcriptReader: readingTranscriptReader
                )
            }
        case .idle:
            return nil
        }
    }

    private func hoveredFeedSourceChanged(_ source: FeedReadingSource?) {
        guard isVisible, presenter.phase == .expanded, presenter.selectedTab == .inbox else { return }
        guard let source else {
            cancelReadingOpen()
            scheduleReadingClose()
            return
        }
        cancelReadingClose()
        if readingDismissedTargetID == source.targetID { return }
        if readingPanel?.isVisible == true && (readingPanel?.alphaValue ?? 0) > 0.1 {
            showReadingWindow(animated: true)
        } else {
            scheduleReadingOpen()
        }
    }

    private func readerHoverChanged(_ hovering: Bool) {
        if presenter.isHoveringReader != hovering {
            presenter.isHoveringReader = hovering
        }
        if hovering {
            cancelReadingClose()
            cancelHoverClose()
        } else {
            scheduleReadingClose()
            scheduleHoverClose()
        }
    }

    private func scheduleReadingOpen() {
        guard let targetID = activeReadingSourceID else { return }
        guard readingDismissedTargetID != targetID else { return }
        if readingPanel?.isVisible == true,
           (readingPanel?.alphaValue ?? 0) > 0.9,
           presenter.readingTarget?.id == targetID {
            return
        }
        cancelReadingOpen()
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.readingOpenTask = nil
            guard self.isVisible,
                  self.activeReadingSourceID == targetID,
                  self.readingDismissedTargetID != targetID else { return }
            if self.presenter.phase == .peek, !self.presenter.isHovering { return }
            self.showReadingWindow(animated: true)
        }
        readingOpenTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.readingOpenDelay, execute: task)
    }

    private func cancelReadingOpen() {
        readingOpenTask?.cancel()
        readingOpenTask = nil
    }

    private var shouldKeepReadingWindowOpen: Bool {
        guard isVisible else { return false }
        let mouse = NSEvent.mouseLocation
        let inReader = presenter.isHoveringReader || (readingPanel?.isVisible == true && readingPanel?.frame.contains(mouse) == true)
        let readerKey = readingPanel?.isKeyWindow == true

        switch presenter.phase {
        case .peek:
            guard presenter.peekItem != nil else { return false }
            let inPeek = presenter.isHovering || (panel?.isVisible == true && panel?.frame.contains(mouse) == true)
            let peekKey = panel?.isKeyWindow == true
            return inPeek || inReader || peekKey || readerKey
        case .expanded:
            guard presenter.selectedTab == .inbox else { return false }
            return presenter.hoveredFeedSource != nil || inReader || readerKey
        case .idle:
            return false
        }
    }

    private func scheduleReadingClose() {
        guard readingPanel?.isVisible == true else { return }
        cancelReadingClose()
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.readingCloseTask = nil
            guard !self.shouldKeepReadingWindowOpen else { return }
            self.hideReadingWindow(animated: true)
        }
        readingCloseTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.readingCloseDelay, execute: task)
    }

    private func cancelReadingClose() {
        readingCloseTask?.cancel()
        readingCloseTask = nil
    }

    private func showReadingWindow(animated: Bool) {
        cancelReadingOpen()
        cancelReadingClose()
        guard let target = resolveActiveReadingTarget(),
              let screen = targetScreen(),
              let readingPanel else { return }

        if presenter.readingTarget != target {
            presenter.readingTarget = target
        }

        let anchorFrame = targetPanelFrame(on: screen)
        let layout = PeekReadingLayout.computeFrame(
            for: target.document,
            headline: target.headline,
            peekFrame: anchorFrame,
            visibleFrame: screen.visibleFrame,
            topInset: presenter.topInset
        )
        readingPanel.present(at: layout.frame, placement: layout.placement, animated: animated)
    }

    private func repositionReadingWindowIfVisible() {
        guard readingPanel?.isVisible == true,
              let target = presenter.readingTarget,
              let screen = targetScreen(),
              let readingPanel else { return }
        let anchorFrame = targetPanelFrame(on: screen)
        let layout = PeekReadingLayout.computeFrame(
            for: target.document,
            headline: target.headline,
            peekFrame: anchorFrame,
            visibleFrame: screen.visibleFrame,
            topInset: presenter.topInset
        )
        readingPanel.present(at: layout.frame, placement: layout.placement, animated: false)
    }

    private func hideReadingWindow(animated: Bool) {
        cancelReadingOpen()
        cancelReadingClose()
        let wasKey = readingPanel?.isKeyWindow == true
        presenter.isHoveringReader = false
        readingPanel?.dismiss(animated: animated)
        if !presenter.isHovering {
            PointerCursorController.shared.reset()
        }
        if wasKey, panel?.isKeyWindow != true, NSApp.isActive {
            NSApp.deactivate()
        }
    }

    private func dismissReadingWindowManually() {
        if let id = presenter.readingTarget?.id ?? activeReadingSourceID {
            readingDismissedTargetID = id
        }
        hideReadingWindow(animated: true)
    }

    private func cancelHoverExpand() {
        hoverExpandTask?.cancel()
        hoverExpandTask = nil
    }

    private func scheduleHoverClose() {
        guard presenter.phase == .expanded, openedByHover else { return }
        cancelHoverClose()
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.openedByHover,
                  !self.presenter.isHovering,
                  !self.presenter.isHoveringReader,
                  self.readingPanel?.isKeyWindow != true,
                  self.presenter.phase == .expanded else { return }
            self.collapse(restoreFocus: false)
        }
        hoverCloseTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hoverCloseDelay, execute: task)
    }

    private func cancelHoverClose() {
        hoverCloseTask?.cancel()
        hoverCloseTask = nil
    }

    /// Collapses the command center and moves focus to the settings window.
    func openSettings(section: SettingsSection? = nil) {
        collapse(restoreFocus: false)
        onOpenSettings?(section)
    }

    func openNativeSessions(_ target: NativeSessionTarget = .last) {
        collapse(restoreFocus: false)
        NativeSessionsWindow.shared.show(target)
    }

    func openMobileLink() {
        collapse(restoreFocus: false)
        MobileLinkWindow.shared.show()
    }

    func collapse(restoreFocus: Bool = true) {
        guard presenter.phase == .expanded else { return }
        openedByHover = false
        cancelHoverClose()
        presenter.hoveredFeedSource = nil
        readingDismissedTargetID = nil
        hideReadingWindow(animated: false)
        PointerCursorController.shared.reset()
        panel?.relinquishKeyWindow()
        presenter.phase = .idle
        updatePanel()
        peekCoordinator.didCollapse()

        // The surface shrinks out from under a still pointer, and SwiftUI doesn't always report
        // that as a hover exit. Once the morph settles, clear a stale hover so the next real
        // hover can expand again.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self, let panel = self.panel, self.presenter.isHovering,
                  !panel.frame.contains(NSEvent.mouseLocation) else { return }
            self.presenter.isHovering = false
        }

        // Hand keyboard focus back to where the user was, unless an action (e.g. jumping to a
        // session) already moved it somewhere else.
        let previous = previousFrontApp
        previousFrontApp = nil
        guard restoreFocus else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self, self.presenter.phase != .expanded,
                  NSApp.isActive, let previous, !previous.isTerminated else { return }
            previous.activate()
        }
    }

    private func handlePeekAction(_ action: PeekAction, item: MasterAttentionItem) {
        hideReadingWindow(animated: false)
        peekCoordinator.perform(action, on: item)
        // Typing a reply in the peek focused AgentPulse; once the peek folds, give focus back to
        // the app the user was in. Actions that jump to a session already moved focus themselves.
        guard presenter.phase != .expanded, let panel, panel.isKeyWindow else { return }
        PointerCursorController.shared.reset()
        panel.relinquishKeyWindow()
        if case .open = action { return }
        if case .executeOption(let option) = action, option.kind == .focus { return }
        if engine.hasVisibleDeliveryInFlight { return }
        if engine.replyDeliveryMode != .background && (!item.liveGateActive || engine.replyDeliveryMode == .visibleChat) {
            if case .reply = action { return }
            if case .executeOption(let option) = action, option.kind == .reply || option.kind == .dispatch { return }
        }
        if NSApp.isActive { NSApp.deactivate() }
    }

    // MARK: - Panel Setup

    private func createPanel() {
        let panel = NotchIslandPanel(
            contentRect: .zero,
            styleMask: [.borderless, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.ignoresMouseEvents = false
        panel.acceptsMouseMovedEvents = true
        panel.appearance = NSAppearance(named: .darkAqua)

        let rootView = NotchIslandView(
            presenter: presenter,
            store: store,
            engine: engine,
            desk: desk,
            onExpand: { [weak self] in self?.expand() },
            onCollapse: { [weak self] in self?.collapse() },
            onPeekAction: { [weak self] action, item in self?.handlePeekAction(action, item: item) },
            onOpenSettings: { [weak self] section in self?.openSettings(section: section) },
            onOpenNativeSessions: { [weak self] in self?.openNativeSessions($0) },
            onOpenMobileLink: { [weak self] in self?.openMobileLink() },
            onQuit: { NSApplication.shared.terminate(nil) }
        )

        let hosting = FirstMouseHostingView(rootView: rootView)
        hosting.sizingOptions = []
        panel.contentView = hosting
        self.panel = panel
    }

    private func createReadingPanel() {
        let readingPanel = PeekReadingPanel(
            contentRect: .zero,
            styleMask: [.borderless, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        readingPanel.isOpaque = false
        readingPanel.backgroundColor = .clear
        readingPanel.hasShadow = true
        readingPanel.animationBehavior = .none
        readingPanel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        readingPanel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        readingPanel.isMovable = false
        readingPanel.isReleasedWhenClosed = false
        readingPanel.hidesOnDeactivate = false
        readingPanel.becomesKeyOnlyIfNeeded = false
        readingPanel.ignoresMouseEvents = false
        readingPanel.acceptsMouseMovedEvents = true
        readingPanel.appearance = NSAppearance(named: .darkAqua)

        let rootView = PeekReadingView(
            presenter: presenter,
            onClose: { [weak self] in self?.dismissReadingWindowManually() },
            onDidCopyAll: { [weak self] in
                // Copying the whole body via the button does not need to keep keyboard focus trapped
                // on the reading panel; release key so moving the pointer away still auto-closes it.
                self?.readingPanel?.relinquishKeyWindow()
            }
        )
        let hosting = HoverTrackingHostingView(rootView: rootView)
        hosting.sizingOptions = []
        hosting.onHoverChanged = { [weak self] hovering in
            self?.readerHoverChanged(hovering)
        }
        readingPanel.contentView = hosting
        self.readingPanel = readingPanel
    }

    private func targetScreen() -> NSScreen? {
        presenter.displayChoice.resolve()
    }

    /// Center width of the virtual notch; close to the narrowest hardware notch.
    private static let virtualNotchWidth: CGFloat = 160

    private func updateMetrics(for screen: NSScreen) {
        let topInset = screen.safeAreaInsets.top
        let metrics: NotchMetrics
        if topInset > 0,
           let leftRect = screen.auxiliaryTopLeftArea,
           let rightRect = screen.auxiliaryTopRightArea {
            let computedNotchWidth = max(160, min(250, screen.frame.width - leftRect.width - rightRect.width))
            metrics = NotchMetrics(
                drawsNotch: true,
                notchWidth: computedNotchWidth,
                notchHeight: max(32, topInset)
            )
        } else if topInset > 0 {
            metrics = NotchMetrics(
                drawsNotch: true,
                notchWidth: 186,
                notchHeight: max(32, topInset)
            )
        } else {
            // No hardware notch (external display, or a Mac without one): draw a virtual notch
            // hanging from the top edge, as tall as the menu bar so the wings line up with it.
            let menuBarHeight = screen.frame.maxY - screen.visibleFrame.maxY
            metrics = NotchMetrics(
                drawsNotch: true,
                notchWidth: Self.virtualNotchWidth,
                notchHeight: menuBarHeight > 0 ? max(24, menuBarHeight) : 24,
                isVirtual: true
            )
        }
        if presenter.metrics != metrics {
            presenter.metrics = metrics
        }
    }

    private func updatePanel(animated: Bool = true) {
        var animated = animated
        guard let panel else { return }
        guard isVisible, let screen = targetScreen() else {
            panel.hideIsland()
            return
        }
        updateMetrics(for: screen)
        if presenter.activeDisplayID != screen.displayID {
            presenter.activeDisplayID = screen.displayID
            AppLogger.shared.info(
                "Island placed on display \(screen.displayID) (\(screen.localizedName), choice=\(presenter.displayChoice.storage), notch=\(presenter.metrics.isVirtual ? "virtual" : "hardware") \(Int(presenter.metrics.notchWidth))x\(Int(presenter.metrics.notchHeight)))",
                category: "island"
            )
            // Jump straight to the new display instead of morphing across screens.
            animated = false
        }

        let targetFrame = targetPanelFrame(on: screen)
        panel.resize(to: targetFrame, on: screen, animated: animated)
    }

    private func targetPanelFrame(on screen: NSScreen) -> NSRect {
        let size = presenter.surfaceSize
        let x = round(screen.frame.midX - size.width / 2)
        let y = screen.frame.maxY - presenter.surfaceTopOffset - size.height
        return NSRect(origin: CGPoint(x: x, y: y), size: size)
    }

    // MARK: - Reactive Auto-Peek & Monitors

    private func observeState() {
        // @Published emits before assignment. Read the current geometry on the main queue.
        Publishers.CombineLatest4(presenter.$phase, presenter.$compact, presenter.$isHovering, presenter.$peekItem)
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updatePanel()
            }
            .store(in: &cancellables)

        presenter.$isHovering
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] hovering in self?.hoverChanged(hovering) }
            .store(in: &cancellables)

        // Folding back to idle while the pointer is still on the island must not re-open it.
        presenter.$phase
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] phase in
                guard let self else { return }
                if phase == .idle {
                    if self.presenter.isHovering { self.hoverExpandSuppressed = true }
                } else {
                    self.cancelHoverExpand()
                }
                if phase != .expanded {
                    self.presenter.hoveredFeedSource = nil
                }
                if phase == .idle {
                    self.hideReadingWindow(animated: false)
                    self.readingDismissedTargetID = nil
                } else if phase == .peek {
                    self.readingDismissedTargetID = nil
                    if self.presenter.isHovering {
                        self.scheduleReadingOpen()
                    }
                } else if phase == .expanded {
                    self.hideReadingWindow(animated: false)
                    self.readingDismissedTargetID = nil
                }
            }
            .store(in: &cancellables)

        presenter.$selectedTab
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] tab in
                guard let self, tab != .inbox else { return }
                self.presenter.hoveredFeedSource = nil
                self.readingDismissedTargetID = nil
                self.hideReadingWindow(animated: false)
            }
            .store(in: &cancellables)

        presenter.$hoveredFeedSource
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] source in
                self?.hoveredFeedSourceChanged(source)
            }
            .store(in: &cancellables)

        presenter.$peekItem
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] item in
                guard let self else { return }
                guard let item else {
                    if self.presenter.phase == .peek {
                        self.hideReadingWindow(animated: false)
                        self.presenter.readingTarget = nil
                    }
                    self.readingDismissedTargetID = nil
                    return
                }
                let peekTargetID = "peek:\(item.id)"
                if let dismissed = self.readingDismissedTargetID {
                    if let sup = item.supersedesID, "peek:\(sup)" == dismissed {
                        self.readingDismissedTargetID = peekTargetID
                    } else if peekTargetID != dismissed {
                        self.readingDismissedTargetID = nil
                    }
                }
                if self.presenter.phase == .peek {
                    if self.readingPanel?.isVisible == true {
                        self.showReadingWindow(animated: true)
                    } else if self.presenter.isHovering, self.readingDismissedTargetID != peekTargetID {
                        self.scheduleReadingOpen()
                    }
                }
            }
            .store(in: &cancellables)

        // Clicking into a hover-opened board pins it open; focusing the peek pauses auto-dismiss.
        NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification, object: panel)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.openedByHover = false
                self?.cancelHoverClose()
                self?.peekCoordinator.interactionChanged()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification, object: panel)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.peekCoordinator.interactionChanged()
                if self?.presenter.phase == .peek {
                    self?.scheduleReadingClose()
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification, object: readingPanel)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.cancelReadingClose()
                self?.cancelHoverClose()
                self?.peekCoordinator.interactionChanged()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification, object: readingPanel)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.peekCoordinator.interactionChanged()
                self?.scheduleReadingClose()
                self?.scheduleHoverClose()
            }
            .store(in: &cancellables)

        presenter.$displayChoice
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updatePanel(animated: false)
                self?.repositionReadingWindowIfVisible()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updatePanel(animated: false)
                self?.repositionReadingWindowIfVisible()
            }
            .store(in: &cancellables)
    }

    private func installMonitors() {
        // Collapse expanded command center when clicking outside the island; also close a
        // key-focused reading window when clicking outside both surfaces.
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.presenter.phase == .expanded {
                    self.collapse()
                    return
                }
                if self.readingPanel?.isVisible == true, !self.shouldKeepReadingWindowOpen {
                    self.hideReadingWindow(animated: true)
                }
            }
        }

        // Escape key closes a key-focused reading window first, or collapses the expanded panel.
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                if self?.readingPanel?.isVisible == true, event.window === self?.readingPanel {
                    self?.dismissReadingWindowManually()
                    return nil
                }
                if self?.presenter.phase == .expanded, self?.handleFocusKey(event) != true {
                    // An input method uses Escape to cancel its own composition first.
                    if (event.window?.firstResponder as? NSTextView)?.hasMarkedText() == true { return event }
                    self?.collapse()
                    return nil
                } else if self?.presenter.phase == .expanded {
                    return nil
                }
                if self?.readingPanel?.isVisible == true, event.window === self?.panel {
                    self?.dismissReadingWindowManually()
                    return nil
                }
            }
            if event.window is NotchIslandPanel,
               event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
               event.charactersIgnoringModifiers == "," {
                self?.openSettings()
                return nil
            }
            if self?.handleFocusKey(event) == true { return nil }
            return event
        }

        swipeMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            self?.trackSwipe(event)
            return event
        }
    }

    private var focusIsOnScreen: Bool {
        presenter.phase == .expanded && presenter.selectedTab == .focus && panel?.isKeyWindow == true
    }

    /// Only the key panel gets here, so other apps never lose a keystroke to the queue.
    private func handleFocusKey(_ event: NSEvent) -> Bool {
        guard focusIsOnScreen, event.window === panel else { return false }
        let editor = panel?.firstResponder as? NSTextView
        let isEditing = editor?.isEditable == true
        if isEditing, let editor, event.keyCode == 36, !editor.hasMarkedText(),
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .shift {
            editor.insertNewlineIgnoringFieldEditor(nil)
            return true
        }
        guard let key = FocusKey.read(characters: event.charactersIgnoringModifiers, keyCode: event.keyCode,
                                      modifiers: event.modifierFlags, isRepeat: event.isARepeat, isEditing: isEditing,
                                      isComposing: editor?.hasMarkedText() == true, page: desk.queue.page) else { return false }
        return desk.perform(key)
    }

    /// Two fingers moving up set the question aside, but only when the text has nothing to scroll.
    private func trackSwipe(_ event: NSEvent) {
        guard event.phase != [] else { return }
        if event.phase.contains(.began) {
            let ready = focusIsOnScreen && event.window === panel && desk.queue.page == .decide && desk.bodyFits && !desk.isEditing
            swipeDistance = ready ? .zero : nil
        }
        guard var distance = swipeDistance else { return }
        let sign: CGFloat = event.isDirectionInvertedFromDevice ? -1 : 1
        distance.height += event.scrollingDeltaY * sign
        distance.width += event.scrollingDeltaX
        swipeDistance = distance
        if event.phase.contains(.ended) {
            swipeDistance = nil
            if distance.height > 90, abs(distance.width) < distance.height / 2 { desk.snooze() }
        } else if event.phase.contains(.cancelled) {
            swipeDistance = nil
        }
    }

    // MARK: - Global HotKey (Option + Space, zero Accessibility permissions required)

    private func registerGlobalHotKey() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData -> OSStatus in
                guard let userData else { return noErr }
                let controller = Unmanaged<NotchIslandController>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in
                    controller.toggleExpanded()
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &hotKeyHandlerRef
        )

        guard status == noErr else { return }

        let hotKeyID = EventHotKeyID(signature: 0x4147_4D53, id: 1) // 'AGMS'
        // kVK_Space (49) + optionKey
        RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(optionKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
    }
}
