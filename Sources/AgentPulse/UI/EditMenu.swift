import AppKit

/// AgentPulse runs as an accessory app with no main menu, and AppKit routes ⌘V / ⌘C / ⌘X / ⌘A / ⌘Z
/// in text fields through the Edit menu's key equivalents. Without one, paste and friends do nothing in
/// any field (Settings, the island's command bar and reply boxes). Accessory apps never show a menu bar,
/// so this menu stays invisible; it only exists so the shortcuts reach the first responder.
enum EditMenu {
    @MainActor
    static func install() {
        install(on: NSApplication.shared)
    }

    @MainActor
    static func install(on app: NSApplication) {
        app.mainMenu = makeMainMenu()
    }

    static func makeMainMenu() -> NSMenu {
        let main = NSMenu(title: "Main")

        // The first item is always treated as the application menu; keep it empty (no ⌘Q / ⌘H here).
        let appItem = NSMenuItem(title: "Agent Pulse", action: nil, keyEquivalent: "")
        appItem.submenu = NSMenu(title: "Agent Pulse")
        main.addItem(appItem)

        let edit = NSMenu(title: "Edit")
        edit.addItem(item("Undo", #selector(UndoManagerActions.undo(_:)), "z"))
        edit.addItem(item("Redo", #selector(UndoManagerActions.redo(_:)), "z", [.command, .shift]))
        edit.addItem(.separator())
        edit.addItem(item("Cut", #selector(NSText.cut(_:)), "x"))
        edit.addItem(item("Copy", #selector(NSText.copy(_:)), "c"))
        edit.addItem(item("Paste", #selector(NSText.paste(_:)), "v"))
        edit.addItem(item("Paste and Match Style", #selector(NSTextView.pasteAsPlainText(_:)), "v", [.command, .option, .shift]))
        edit.addItem(item("Select All", #selector(NSText.selectAll(_:)), "a"))

        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        editItem.submenu = edit
        main.addItem(editItem)
        return main
    }

    private static func item(
        _ title: String,
        _ action: Selector,
        _ key: String,
        _ modifiers: NSEvent.ModifierFlags = .command
    ) -> NSMenuItem {
        // target nil: the action goes to the first responder (the focused field's editor).
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        return item
    }
}

/// `undo:` / `redo:` are implemented by the responder chain (NSTextView's undo manager) but aren't
/// declared on a public class we can reference with #selector, so declare them here.
@objc private protocol UndoManagerActions {
    func undo(_ sender: Any?)
    func redo(_ sender: Any?)
}
