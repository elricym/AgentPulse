import AppKit
import Darwin
import SwiftUI

@main
struct AgentPulseMain {
    static func main() {
        // Never allow writes to closed sockets/pipes (e.g. timed-out hook clients) to kill the app with SIGPIPE.
        Darwin.signal(SIGPIPE, SIG_IGN)
        AppLogger.shared.installUncaughtExceptionHandler()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        AppLogger.shared.info("Launching AgentPulse v\(version)", category: "lifecycle")

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var store: StateStore!
    private var workstreamEngine: WorkstreamEngine!
    private var hookManager: HookManager!
    private var islandController: NotchIslandController!
    private var menuBarController: MenuBarController!
    private var settingsController: SettingsWindowController!
    private var mobile: MobileBridge?

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if let directory = ProcessInfo.processInfo.environment["PULSE_LAB_DIR"] {
            store = StateStore(startMonitoring: false)
            let db = MasterDatabase(baseDir: URL(fileURLWithPath: directory))
            workstreamEngine = WorkstreamEngine(store: store, database: db, isolatedDemo: true)
            connectNativeSessions()
            if ProcessInfo.processInfo.environment["PULSE_CARD_CHECK"] == "1" {
                NativeWindowCheck.checkCard(store: store, engine: workstreamEngine, directory: directory)
            } else if ProcessInfo.processInfo.environment["PULSE_LOOK_CHECK"] == "1" {
                LookCheck.start(store: store, engine: workstreamEngine, directory: directory)
            } else if ProcessInfo.processInfo.environment["PULSE_FOCUS_CHECK"] == "1" {
                FocusCheck.start(store: store, engine: workstreamEngine, directory: directory)
            } else if ProcessInfo.processInfo.environment["PULSE_NATIVE_WINDOW"] == "1" {
                PointerCursorController.enableBackgroundCursor()
                EditMenu.install()
                NativeSessionsWindow.shared.show()
            }
            return
        }
        #endif
        // Prevent duplicate instances
        if let bundleID = Bundle.main.bundleIdentifier {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            if running.count > 1 {
                AppLogger.shared.info("Duplicate instance detected (\(running.count) running); terminating", category: "lifecycle")
                AppLogger.shared.flushSync()
                NSApp.terminate(nil)
                return
            }
        }

        PointerCursorController.enableBackgroundCursor()
        EditMenu.install()
        store = StateStore()
        workstreamEngine = WorkstreamEngine(store: store)
        connectNativeSessions()
        hookManager = HookManager()
        islandController = NotchIslandController(
            store: store,
            engine: workstreamEngine
        )
        settingsController = SettingsWindowController(
            presenter: islandController.presenter,
            store: store,
            engine: workstreamEngine,
            hookManager: hookManager
        )
        islandController.onOpenSettings = { [weak self] section in
            self?.settingsController.show(section: section)
        }
        menuBarController = MenuBarController(
            store: store,
            engine: workstreamEngine,
            islandController: islandController
        )
        VoiceInputController.shared.warmUpLocalEngineIfReady()
        AppLogger.shared.info(
            "AgentPulse ready (socketOnline=\(workstreamEngine.socketOnline), log=\(AppLogger.shared.logURL.path))",
            category: "lifecycle"
        )
    }

    private func connectNativeSessions() {
        NativeSessions.shared.store = store
        NativeSessions.shared.engine = workstreamEngine
        let link = MobileLink()
        mobile = MobileBridge(store: store, engine: workstreamEngine, link: link)
        MobileLinkWindow.shared.link = link
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppLogger.shared.info("AgentPulse terminating cleanly", category: "lifecycle")
        NativeSessions.shared.shutdown()
        mobile?.stop()
        workstreamEngine?.shutdown()
        AppLogger.shared.flushSync()
    }
}
