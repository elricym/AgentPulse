import AppKit

/// Which display the island lives on. Persisted as a string in UserDefaults.
enum IslandDisplayChoice: Equatable {
    /// Built-in notch screen when present, otherwise the main display.
    case auto
    /// The display that carries the menu bar.
    case primary
    /// A specific display. The name is the fallback when the display ID changes after reconnecting.
    case display(id: CGDirectDisplayID, name: String)

    init(storage: String?) {
        guard let storage else { self = .auto; return }
        if storage == "primary" { self = .primary; return }
        let parts = storage.split(separator: ":", maxSplits: 2).map(String.init)
        if parts.count == 3, parts[0] == "display", let id = CGDirectDisplayID(parts[1]) {
            self = .display(id: id, name: parts[2])
        } else {
            self = .auto
        }
    }

    var storage: String {
        switch self {
        case .auto: return "auto"
        case .primary: return "primary"
        case let .display(id, name): return "display:\(id):\(name)"
        }
    }

    /// The screen to place the island on. Falls back to `.auto` when a chosen display is disconnected.
    func resolve(in screens: [NSScreen] = NSScreen.screens) -> NSScreen? {
        switch self {
        case .auto:
            return screens.first(where: \.hasNotch) ?? NSScreen.main ?? screens.first
        case .primary:
            return screens.first
        case let .display(id, name):
            return screens.first(where: { $0.displayID == id })
                ?? screens.first(where: { $0.localizedName == name })
                ?? IslandDisplayChoice.auto.resolve(in: screens)
        }
    }

    /// Whether the chosen display is currently connected (always true for `.auto` / `.primary`).
    func isAvailable(in screens: [NSScreen] = NSScreen.screens) -> Bool {
        guard case let .display(id, name) = self else { return true }
        return screens.contains { $0.displayID == id || $0.localizedName == name }
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    var hasNotch: Bool { safeAreaInsets.top > 0 }
}
