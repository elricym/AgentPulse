import AppKit
import Combine
import SwiftUI

@MainActor
final class MenuBarController: NSObject {
    private let statusItem: NSStatusItem
    private let store: StateStore
    private let engine: WorkstreamEngine
    private let islandController: NotchIslandController
    private var cancellables = Set<AnyCancellable>()
    private var lastBadgeKey: String?

    init(
        store: StateStore,
        engine: WorkstreamEngine,
        islandController: NotchIslandController
    ) {
        self.store = store
        self.engine = engine
        self.islandController = islandController
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        NativeSessionsWindow.shared.openVoiceSettings = { [weak islandController] in
            islandController?.openSettings(section: .voice)
        }
        configureStatusButton()
        observeState()
        updateStatusItem()
    }

    private func configureStatusButton() {
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(handleStatusClick(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    private func observeState() {
        // Mirror the island's compact signal so the menu bar and the notch always show the same number.
        islandController.presenter.$compact
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateStatusItem()
            }
            .store(in: &cancellables)
    }

    private func updateStatusItem() {
        guard let button = statusItem.button else { return }

        let signal = islandController.presenter.compact
        let orbMode: PulseOrbMode
        let labelText: String
        let badgeKey: String

        switch signal {
        case let .alert(severity, count, _, _):
            orbMode = .from(severity: severity)
            labelText = " \(count)!"
            badgeKey = "alert-\(severity)-\(count)"
        case let .activity(running, agent, _, _):
            orbMode = running > 0 ? .working : .idle
            labelText = " \(running)"
            badgeKey = "activity-\(running)-\(agent.map { "\($0)" } ?? "-")"
        }

        // Always still. Each new image makes AppKit redraw the whole item on every screen.
        guard badgeKey != lastBadgeKey else { return }
        lastBadgeKey = badgeKey
        button.image = Self.drawStatusOrb(mode: orbMode)
        button.imagePosition = .imageLeading

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: NSColor.labelColor
        ]
        button.attributedTitle = NSAttributedString(string: labelText, attributes: attrs)
    }

    static func drawStatusOrb(mode: PulseOrbMode) -> NSImage {
        // The ring is inset in its canvas. Allow one extra point for the optical margin.
        let side = ControlSize.icon + Stroke.hair
        let glyph = Color.white.frame(width: side, height: side)
            .mask(PulseOrbView(mode: mode, size: side, animated: false).still)
        let renderer = ImageRenderer(content: glyph)
        renderer.scale = 2
        let image = renderer.nsImage ?? NSImage(size: NSSize(width: side, height: side))
        image.isTemplate = false
        return image
    }

    @objc private func handleStatusClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            islandController.toggleExpanded()
            return
        }
        if event.type == .rightMouseUp {
            showContextMenu()
        } else {
            islandController.toggleExpanded()
        }
    }

    private func showContextMenu() {
        let menu = NSMenu()

        let expandItem = NSMenuItem(
            title: islandController.presenter.phase == .expanded ? T("收起灵动岛 (⌥Space)", "Collapse island (⌥Space)") : T("展开 Master 总控台 (⌥Space)", "Open Pulse (⌥Space)"),
            action: #selector(menuToggleExpand),
            keyEquivalent: ""
        )
        expandItem.target = self
        menu.addItem(expandItem)

        let sessionsItem = NSMenuItem(title: T("原生会话…", "Sessions…"), action: #selector(menuSessions), keyEquivalent: "")
        sessionsItem.target = self
        menu.addItem(sessionsItem)

        if let link = MobileLinkWindow.shared.link {
            let phoneItem = NSMenuItem(title: link.stage.menuTitle, action: #selector(menuMobileLink), keyEquivalent: "")
            phoneItem.target = self
            menu.addItem(phoneItem)
        }

        let visItem = NSMenuItem(
            title: islandController.isVisible ? T("隐藏顶部灵动岛", "Hide island") : T("显示顶部灵动岛", "Show island"),
            action: #selector(menuToggleVisibility),
            keyEquivalent: ""
        )
        visItem.target = self
        menu.addItem(visItem)

        let quietItem = NSMenuItem(title: T("勿扰（不自动弹出）", "Do not disturb (no popups)"), action: #selector(menuToggleQuiet), keyEquivalent: "")
        quietItem.target = self
        quietItem.state = islandController.presenter.quietMode ? .on : .off
        menu.addItem(quietItem)

        menu.addItem(.separator())

        let demoItem = NSMenuItem(
            title: store.isDemoMode ? T("退出 Demo 演示", "Leave demo") : T("启动 Demo 演示", "Start demo"),
            action: #selector(menuToggleDemo),
            keyEquivalent: ""
        )
        demoItem.target = self
        menu.addItem(demoItem)

        let boardItem = NSMenuItem(title: T("打开 BOARD.md 进度账本", "Open BOARD.md progress log"), action: #selector(menuOpenBoard), keyEquivalent: "")
        boardItem.target = self
        menu.addItem(boardItem)

        let policyItem = NSMenuItem(title: T("编辑 policy.md 规则", "Edit policy.md rules"), action: #selector(menuOpenPolicy), keyEquivalent: "")
        policyItem.target = self
        menu.addItem(policyItem)

        let memoryItem = NSMenuItem(title: T("打开 MEMORY.md 长期记忆", "Open MEMORY.md long-term memory"), action: #selector(menuOpenMemory), keyEquivalent: "")
        memoryItem.target = self
        menu.addItem(memoryItem)

        let refreshItem = NSMenuItem(title: T("立即同步", "Sync now"), action: #selector(menuRefresh), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: T("设置…", "Settings…"), action: #selector(menuOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let quitItem = NSMenuItem(title: T("退出 Agent Pulse", "Quit Agent Pulse"), action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func menuToggleExpand() { islandController.toggleExpanded() }
    @objc private func menuSessions() { islandController.openNativeSessions() }
    @objc private func menuMobileLink() { islandController.openMobileLink() }
    @objc private func menuToggleVisibility() { islandController.toggleVisibility() }
    @objc private func menuToggleQuiet() { islandController.presenter.quietMode.toggle() }
    @objc private func menuToggleDemo() { store.toggleDemoMode() }
    @objc private func menuOpenBoard() { engine.openBoardMarkdown() }
    @objc private func menuOpenPolicy() { engine.openPolicyMarkdown() }
    @objc private func menuOpenMemory() { engine.openMemoryMarkdown() }
    @objc private func menuRefresh() {
        engine.syncNow()
    }
    @objc private func menuOpenSettings() { islandController.openSettings() }
    @objc private func menuQuit() { NSApplication.shared.terminate(nil) }
}
