import AppKit
import SwiftUI

/// Standard titled window. The app runs as an accessory without a main menu, so ⌘W / ⌘, are handled here.
private final class SettingsWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, let key = event.charactersIgnoringModifiers?.lowercased() {
            switch key {
            case "w", ",":
                performClose(nil)
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        performClose(sender)
    }
}

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let navigation = SettingsNavigation()
    private let presenter: IslandPresenter
    private let store: StateStore
    private let engine: WorkstreamEngine
    private let hookManager: HookManager
    private var window: NSWindow?

    init(presenter: IslandPresenter, store: StateStore, engine: WorkstreamEngine, hookManager: HookManager) {
        self.presenter = presenter
        self.store = store
        self.engine = engine
        self.hookManager = hookManager
        super.init()
    }

    var isVisible: Bool { window?.isVisible ?? false }

    func show(section: SettingsSection? = nil) {
        if let section {
            navigation.section = section
        }
        hookManager.refreshStatuses()

        let window = self.window ?? makeWindow()
        window.title = T("Agent Pulse 设置", "Agent Pulse Settings")
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> NSWindow {
        let window = SettingsWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 540),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = NSColor(Nocturne.ground)
        window.minSize = NSSize(width: 640, height: 440)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.delegate = self

        let rootView = SettingsView(
            navigation: navigation,
            presenter: presenter,
            store: store,
            engine: engine,
            hookManager: hookManager
        )
        let hosting = NSHostingController(rootView: rootView)
        // The window owns its size. By default the hosting controller pushes each pane's ideal size into
        // the window's min size, which made the Hooks pane stretch the window past the screen.
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 760, height: 540))
        window.center()
        // Restores the last position/size if one was saved; otherwise keeps the centered default.
        window.setFrameAutosaveName("AgentPulseSettingsWindow")
        clampToScreen(window)
        self.window = window
        return window
    }

    /// Pulls a restored frame (possibly saved while oversized) back inside the screen's visible area.
    private func clampToScreen(_ window: NSWindow) {
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        var frame = window.frame
        frame.size.width = min(max(frame.width, window.minSize.width), visible.width)
        frame.size.height = min(max(frame.height, window.minSize.height), visible.height)
        frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        if frame != window.frame {
            window.setFrame(frame, display: false)
        }
    }

    func windowWillClose(_ notification: Notification) {
        PointerCursorController.shared.reset()
    }
}
