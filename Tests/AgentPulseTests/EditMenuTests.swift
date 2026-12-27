import AppKit
import Testing
@testable import AgentPulse

@MainActor
@Suite("EditMenu")
struct EditMenuTests {
    private func editMenu() throws -> NSMenu {
        let main = EditMenu.makeMainMenu()
        let edit = try #require(main.items.first { $0.title == "Edit" }?.submenu)
        return edit
    }

    @Test func appMenuComesFirstAndHasNoShortcuts() throws {
        let main = EditMenu.makeMainMenu()
        #expect(main.items.count == 2)
        let appMenu = try #require(main.items.first?.submenu)
        #expect(appMenu.items.isEmpty)
        #expect(main.items[1].title == "Edit")
    }

    @Test(arguments: [
        ("v", "paste:"),
        ("c", "copy:"),
        ("x", "cut:"),
        ("a", "selectAll:"),
        ("z", "undo:"),
    ])
    func commandShortcutsReachFirstResponder(key: String, action: String) throws {
        let item = try #require(try editMenu().items.first {
            $0.keyEquivalent == key && $0.keyEquivalentModifierMask == .command
        })
        #expect(item.action == NSSelectorFromString(action))
        #expect(item.target == nil)
    }

    @Test func redoIsShiftCommandZ() throws {
        let item = try #require(try editMenu().items.first { $0.action == NSSelectorFromString("redo:") })
        #expect(item.keyEquivalent == "z")
        #expect(item.keyEquivalentModifierMask == [.command, .shift])
    }

    @Test func doesNotClaimWindowShortcuts() throws {
        // ⌘W / ⌘, / ⌘Q stay with SettingsWindow and the menu bar item.
        let keys = try editMenu().items.filter { $0.keyEquivalentModifierMask == .command }.map(\.keyEquivalent)
        #expect(!keys.contains("w"))
        #expect(!keys.contains(","))
        #expect(!keys.contains("q"))
    }

    /// Through AppKit's own key-equivalent matching: once installed, ⌘V is claimed by the menu.
    /// (Delivery to the focused field needs a key window, which the test host can't have; that part
    /// is checked in the running app.)
    @Test func installedMenuHandlesCommandV() throws {
        let app = NSApplication.shared
        let previousMenu = app.mainMenu
        defer { app.mainMenu = previousMenu }

        app.mainMenu = nil
        EditMenu.install(on: app)

        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: 0, context: nil,
            characters: "v", charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9
        ))
        #expect(app.mainMenu?.performKeyEquivalent(with: event) == true)
    }
}
