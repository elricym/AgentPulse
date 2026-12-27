import Foundation

/// Decides when an open item deserves a push. It reads no clock, screen or engine state: the caller passes them in.
enum PushPolicy {
    /// No keyboard or mouse input for this long counts as away from the Mac. First guess, to be tuned in use.
    static let idleThreshold: TimeInterval = 2 * 60

    /// How long a handled item ID stays quiet. The engine uses `decision:<session>` again for the session's next
    /// question, so an ID cannot be silenced for good. This only covers an item that flickers.
    static let handledCooldown: TimeInterval = 30

    /// How long to leave a phone alone after Apple says there were too many requests. Apple gives no figure,
    /// so this is a first guess, borrowed from the 15 minutes it asks for after a server error.
    static let rateLimitDelay: TimeInterval = 15 * 60

    /// How long to wait after a push could not leave the Mac, so being offline does not become a tight loop. First guess.
    static let notSentDelay: TimeInterval = 60

    struct Item: Equatable {
        let id: String
        /// Nil when nothing is asked of the user, such as a finished turn or an advisory item.
        let need: PushNeed?
        /// The session stopped and Pulse has not confirmed that it needs the user.
        let isTentative: Bool
        /// The provisional item this one replaces. It is the same matter under a new ID.
        var supersedesID: String? = nil
    }

    struct Phone: Equatable {
        /// Stays the same for a paired phone when its device token changes, so an item is not pushed to it twice.
        let id: String
        let token: APNsDeviceToken
        /// When the Mac last received this token from the phone, by the Mac's clock.
        let registeredAt: Date
    }

    struct Presence: Equatable {
        var isMacLocked: Bool
        /// Nil when unknown, which counts as in use.
        var lastMacInput: Date?
        var isPhoneInForeground: Bool

        /// The earliest time a push is allowed if nothing changes. Nil when only a change can allow it.
        fileprivate func allowsPush(from now: Date) -> Date? {
            if isPhoneInForeground { return nil }
            if isMacLocked { return now }
            return lastMacInput.map { max(now, $0.addingTimeInterval(PushPolicy.idleThreshold)) }
        }
    }

    /// One notice for one phone. Hand it back to `PushLedger.settle` with the outcome.
    struct Push: Equatable {
        let itemID: String
        let notice: PushNoticeID
        let need: PushNeed
        let phone: Phone
    }

    struct Withdrawal: Equatable {
        let notice: PushNoticeID
        let phone: Phone
    }

    struct Decision: Equatable {
        var pushes: [Push] = []
        /// Notices to take down, each listed once per phone. Best effort: the phone still checks the item when opened.
        var withdrawals: [Withdrawal] = []
        /// Pass this to the next call. It already counts `pushes` as being sent.
        var ledger: PushLedger
        /// Call `decide` again at this time even if nothing has changed, or an open item may never be pushed.
        /// Nil when only a change can lead to a push. Each decision replaces the time from the one before.
        var nextCheck: Date?
    }

    /// Call it:
    /// - when items, presence, phones or the APNs settings change;
    /// - after each `PushLedger.settle`;
    /// - at the last decision's `nextCheck`.
    ///
    /// `openItems` is every item open now. One that is missing has been handled, so do not call this
    /// before the engine has loaded its state. `configuration` is `APNsCredentials.fingerprint`.
    static func decide(openItems: [Item], presence: Presence, phones: [Phone], configuration: String,
                       ledger: PushLedger, now: Date) -> Decision {
        var decision = Decision(ledger: ledger)
        var entries = ledger.entries

        for item in openItems {
            guard let old = item.supersedesID, entries[item.id] == nil, let entry = entries.removeValue(forKey: old) else { continue }
            entries[item.id] = entry
        }

        let replacedIDs = Set(openItems.compactMap(\.supersedesID))
        let needed = openItems.filter { $0.need != nil && !replacedIDs.contains($0.id) }
        let neededIDs = Set(needed.map(\.id))

        for (id, old) in entries.sorted(by: { $0.key < $1.key }) {
            var entry = old
            if entry.handledAt == nil, !neededIDs.contains(id) { entry.handledAt = now }
            guard let handledAt = entry.handledAt else { continue }
            // A push still being sent is withdrawn by a later call, once its result is in.
            for (phoneID, delivery) in entry.deliveries.sorted(by: { $0.key < $1.key }) where delivery == .mayBeShown {
                if let phone = phones.first(where: { $0.id == phoneID }) {
                    decision.withdrawals.append(Withdrawal(notice: entry.notice, phone: phone))
                }
                entry.deliveries[phoneID] = nil
            }
            let isOver = !entry.isSending && now >= handledAt.addingTimeInterval(handledCooldown)
            entries[id] = isOver ? nil : entry
        }

        let allowedFrom = presence.allowsPush(from: now)
        for item in needed where !item.isTentative {
            guard let need = item.need else { continue }
            var entry = entries[item.id] ?? PushLedger.Entry()
            // Settling the push that is still being sent leads to the next call.
            if entry.handledAt != nil, entry.isSending { continue }
            let quietUntil = entry.handledAt?.addingTimeInterval(handledCooldown)

            for phone in phones {
                let attempt = PushLedger.Attempt(token: phone.token, configuration: configuration, at: now)
                guard let allowedFrom, entry.canPush(attempt, to: phone), !ledger.isDead(attempt, phone: phone) else { continue }
                let ready = [allowedFrom, quietUntil, ledger.pausedUntil(phone)].compactMap { $0 }.max()!
                if ready <= now {
                    entry.deliveries[phone.id] = .sending(attempt)
                    decision.pushes.append(Push(itemID: item.id, notice: entry.notice, need: need, phone: phone))
                } else {
                    decision.nextCheck = min(decision.nextCheck ?? ready, ready)
                }
            }
            entries[item.id] = entry
        }

        decision.ledger.entries = entries
        return decision
    }
}

/// Remembers what each phone was sent, so an item reaches it once and is withdrawn once.
struct PushLedger: Equatable {
    fileprivate struct Attempt: Equatable {
        let token: APNsDeviceToken
        let configuration: String
        let at: Date
    }

    /// A phone with no delivery has not been sent the item, or the push certainly did not go through.
    fileprivate enum Delivery: Equatable {
        case sending(Attempt)
        /// Apple accepted it, or the result is unknown. Never sent again.
        case mayBeShown
        /// Apple turned it down. Tried again only with other settings or another device token.
        case misconfigured(Attempt)
    }

    fileprivate struct Entry: Equatable {
        var notice = PushNoticeID()
        var deliveries: [String: Delivery] = [:]
        /// Once set, this entry pushes nothing more. The same ID starts afresh after the cooldown.
        var handledAt: Date?

        var isSending: Bool {
            deliveries.values.contains { if case .sending = $0 { true } else { false } }
        }

        func canPush(_ attempt: Attempt, to phone: PushPolicy.Phone) -> Bool {
            switch deliveries[phone.id] {
            case nil: return true
            case .sending, .mayBeShown: return false
            case let .misconfigured(last): return last.configuration != attempt.configuration || last.token != attempt.token
            }
        }
    }

    private struct Pause: Equatable {
        let token: APNsDeviceToken
        let until: Date
    }

    fileprivate var entries: [String: Entry] = [:]
    /// Both apply to every item, not just the one that ran into the problem. Keyed by phone ID.
    private var pauses: [String: Pause] = [:]
    private var deadTokens: [String: Attempt] = [:]

    init() {}

    fileprivate func pausedUntil(_ phone: PushPolicy.Phone) -> Date? {
        guard let pause = pauses[phone.id], pause.token == phone.token else { return nil }
        return pause.until
    }

    /// A dead token is good again if the phone hands it over once more, or if the server was wrong and the settings changed.
    fileprivate func isDead(_ attempt: Attempt, phone: PushPolicy.Phone) -> Bool {
        guard let dead = deadTokens[phone.id] else { return false }
        return dead.token == attempt.token && dead.configuration == attempt.configuration && phone.registeredAt <= dead.at
    }

    /// Records the outcome of one push. Call `PushPolicy.decide` afterwards. Withdrawals are not recorded.
    mutating func settle(_ push: PushPolicy.Push, outcome: PushOutcome, now: Date) {
        let phoneID = push.phone.id
        guard let id = entries.first(where: { $0.value.notice == push.notice })?.key,
              case let .sending(attempt)? = entries[id]?.deliveries[phoneID] else { return }

        let delivery: Delivery?
        switch outcome {
        case .accepted, .unknown:
            delivery = .mayBeShown
        case .misconfigured:
            delivery = .misconfigured(attempt)
        case .deviceTokenInvalid:
            delivery = nil
            deadTokens[phoneID] = attempt
        case .rateLimited:
            delivery = nil
            pause(phoneID, attempt.token, until: now.addingTimeInterval(PushPolicy.rateLimitDelay))
        case .notSent:
            delivery = nil
            pause(phoneID, attempt.token, until: now.addingTimeInterval(PushPolicy.notSentDelay))
        }
        entries[id]?.deliveries[phoneID] = delivery
    }

    /// Two pushes can fail for different reasons. The longer wait stands.
    private mutating func pause(_ phoneID: String, _ token: APNsDeviceToken, until: Date) {
        if let current = pauses[phoneID], current.token == token, current.until > until { return }
        pauses[phoneID] = Pause(token: token, until: until)
    }
}
