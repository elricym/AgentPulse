import Foundation

/// Why the phone is being notified.
enum PushNeed: Equatable, Sendable {
    case decision
    /// An error or conflict that will not clear without the user.
    case intervention
}

/// Chosen per phone, which may not use the Mac's interface language.
enum PushLanguage: Sendable {
    case chinese, english
}

/// A random ID that says nothing about the item. The phone hands it back to the Mac to check the item's real state.
struct PushNoticeID: Hashable, Sendable {
    private let value = UUID()
    var text: String { value.uuidString.lowercased() }
}

/// Everything Apple gets to see. It has no field for a title, project or conversation text, so none can be sent.
struct PushNotice: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case alert(PushNeed, PushLanguage)
        /// Asks the app to take down an earlier alert. iOS may delay or drop it.
        case withdrawal
    }

    let id: PushNoticeID
    let kind: Kind

    var payload: Data {
        let body: [String: Any]
        switch kind {
        case let .alert(need, language):
            body = ["aps": ["alert": ["body": Self.message(need, language)], "sound": "default"], "notice": id.text]
        case .withdrawal:
            // Anything else inside `aps` would make this a visible notification.
            body = ["aps": ["content-available": 1], "withdraw": id.text]
        }
        // Only fixed strings and a UUID go in, so this cannot fail.
        return try! JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
    }

    private static func message(_ need: PushNeed, _ language: PushLanguage) -> String {
        switch (need, language) {
        case (.decision, .chinese):     return "有 1 件事等你决定"
        case (.decision, .english):     return "1 thing needs your decision"
        case (.intervention, .chinese): return "有 1 件事出了问题，需要你处理"
        case (.intervention, .english): return "1 thing went wrong and needs you"
        }
    }
}
