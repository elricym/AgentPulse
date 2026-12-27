import AppKit
import SwiftUI
import XCTest
@testable import AgentPulse

@MainActor
final class NotchIslandPanelTests: XCTestCase {
    func testFirstMouseHostingViewAcceptsFirstClickWhenInactive() {
        let hosting = FirstMouseHostingView(rootView: Text("Island"))
        XCTAssertTrue(hosting.acceptsFirstMouse(for: nil))
    }

    func testPanelRoutesCommandEditShortcutsThroughMainMenu() throws {
        let app = NSApplication.shared
        let previousMenu = app.mainMenu
        defer { app.mainMenu = previousMenu }

        app.mainMenu = nil
        EditMenu.install(on: app)

        let panel = NotchIslandPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.borderless, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(panel.canBecomeKey)
        XCTAssertFalse(panel.becomesKeyOnlyIfNeeded)

        let pasteEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "v",
            charactersIgnoringModifiers: "v",
            isARepeat: false,
            keyCode: 9
        ))
        XCTAssertTrue(panel.performKeyEquivalent(with: pasteEvent))
    }
}
