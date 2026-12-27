import Foundation
import Testing
@testable import AgentPulse

private let start = Date(timeIntervalSince1970: 1_800_000_000)
private let accepted = PushOutcome.accepted(apnsID: UUID())
private let unknown = PushOutcome.unknown("URLError-1001")
private let rateLimited = PushOutcome.rateLimited("TooManyRequests")
private let misconfigured = PushOutcome.misconfigured("BadTopic")
private let deadToken = PushOutcome.deviceTokenInvalid("Unregistered", since: nil)
private let notSent = PushOutcome.notSent("URLError-1009")

private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

@Suite struct PushPolicyTests {
    private let away = PushPolicy.Presence(isMacLocked: true, lastMacInput: start, isPhoneInForeground: false)
    private let atMac = PushPolicy.Presence(isMacLocked: false, lastMacInput: start, isPhoneInForeground: false)
    private let phoneOpen = PushPolicy.Presence(isMacLocked: true, lastMacInput: start, isPhoneInForeground: true)
    private let phone = Self.makePhone("phone", token: "aa")
    private let tablet = Self.makePhone("tablet", token: "bb")

    private static func makePhone(_ id: String, token: String, registered seconds: TimeInterval = -1000) -> PushPolicy.Phone {
        PushPolicy.Phone(id: id, token: APNsDeviceToken(hex: token)!, registeredAt: at(seconds))
    }

    private func item(_ id: String = "a", need: PushNeed? = .decision, tentative: Bool = false, replacing old: String? = nil) -> PushPolicy.Item {
        PushPolicy.Item(id: id, need: need, isTentative: tentative, supersedesID: old)
    }

    private func decide(_ items: [PushPolicy.Item], _ presence: PushPolicy.Presence, _ ledger: PushLedger = .init(),
                        after seconds: TimeInterval = 0, phones: [PushPolicy.Phone]? = nil,
                        configuration: String = "settings") -> PushPolicy.Decision {
        PushPolicy.decide(openItems: items, presence: presence, phones: phones ?? [phone], configuration: configuration,
                          ledger: ledger, now: at(seconds))
    }

    /// Pushes one item at `start` and records the outcome.
    private func pushed(_ outcome: PushOutcome = accepted) throws -> (notice: PushNoticeID, ledger: PushLedger) {
        var decision = decide([item()], away)
        let push = try #require(decision.pushes.first)
        decision.ledger.settle(push, outcome: outcome, now: start)
        return (push.notice, decision.ledger)
    }

    // MARK: What is worth a push

    @Test func pushesConfirmedDecisionsAndProblemsOnly() {
        let result = decide([
            item("decision"), item("problem", need: .intervention),
            item("tentative", tentative: true), item("finished", need: nil),
        ], away)
        #expect(result.pushes.map(\.itemID) == ["decision", "problem"])
        #expect(result.pushes.map(\.need) == [.decision, .intervention])
        #expect(result.withdrawals.isEmpty)
    }

    @Test func tentativeItemIsPushedOnceConfirmed() {
        let first = decide([item(tentative: true)], away)
        #expect(first.pushes.isEmpty && first.nextCheck == nil)
        #expect(decide([item()], away, first.ledger).pushes.count == 1)
    }

    // MARK: Where the user is

    @Test func waitsWhileTheMacIsInUseThenPushesAtTheReturnedTime() throws {
        #expect(PushPolicy.idleThreshold == 120)
        let inUse = decide([item()], atMac, after: 50)
        #expect(inUse.pushes.isEmpty)
        #expect(inUse.nextCheck == at(120))
        #expect(decide([item()], atMac, inUse.ledger, after: 119).pushes.isEmpty)
        #expect(decide([item()], atMac, inUse.ledger, after: 120).pushes.count == 1)
    }

    @Test func pushesAtOnceWhenTheMacLocks() {
        let inUse = decide([item()], atMac, after: 1)
        #expect(decide([item()], away, inUse.ledger, after: 2).pushes.count == 1)
    }

    @Test func itemHandledBeforeLeavingIsNeverPushed() {
        let inUse = decide([item()], atMac)
        let handled = decide([], atMac, inUse.ledger, after: 10)
        let left = decide([], away, handled.ledger, after: 200)
        #expect(handled.pushes.isEmpty && handled.withdrawals.isEmpty)
        #expect(left.pushes.isEmpty && left.withdrawals.isEmpty)
        #expect(left.ledger == PushLedger())
    }

    @Test func unknownLastInputCountsAsInUse() {
        let result = decide([item()], .init(isMacLocked: false, lastMacInput: nil, isPhoneInForeground: false), after: 9999)
        #expect(result.pushes.isEmpty && result.nextCheck == nil)
    }

    @Test func holdsBackWhileThePhoneIsInForeground() {
        let onPhone = decide([item()], phoneOpen)
        // Leaving the foreground is a change of its own, so there is no time to wait for.
        #expect(onPhone.pushes.isEmpty && onPhone.nextCheck == nil)
        #expect(decide([item()], away, onPhone.ledger).pushes.count == 1)
    }

    // MARK: Once per item and phone

    @Test func doesNotPushAgainWhileSendingOrOnceAppleMayHaveIt() throws {
        let sending = decide([item()], away)
        #expect(decide([item()], away, sending.ledger, after: 60).pushes.isEmpty)
        for outcome in [accepted, unknown] {
            let ledger = try pushed(outcome).ledger
            // Neither time, new settings nor a new device token makes this phone get it twice.
            let later = decide([item()], away, ledger, after: 86_400,
                               phones: [Self.makePhone("phone", token: "cc", registered: 80_000)], configuration: "new")
            #expect(later.pushes.isEmpty && later.nextCheck == nil)
        }
    }

    @Test func masterCardReplacingAProvisionalItemIsTheSameMatter() throws {
        let (notice, ledger) = try pushed()
        let card = item("card", replacing: "a")
        let replaced = decide([card], away, ledger)
        #expect(replaced.pushes.isEmpty && replaced.withdrawals.isEmpty)
        #expect(decide([item(), card], away, ledger).pushes.isEmpty)
        #expect(decide([], away, replaced.ledger).withdrawals.map(\.notice) == [notice])
    }

    // MARK: Trying again after a refusal

    @Test func rateLimitIsRetriedOnlyAfterTheDelay() throws {
        let (notice, ledger) = try pushed(rateLimited)
        let delay = PushPolicy.rateLimitDelay
        let waiting = decide([item()], away, ledger, after: 1)
        #expect(waiting.pushes.isEmpty)
        #expect(waiting.nextCheck == at(delay))
        #expect(decide([item()], away, waiting.ledger, after: delay - 1).pushes.isEmpty)
        #expect(decide([item()], away, waiting.ledger, after: delay).pushes.map(\.notice) == [notice])
    }

    @Test func rateLimitHoldsBackOtherItemsForThatPhoneOnly() throws {
        let ledger = try pushed(rateLimited).ledger
        let result = decide([item(), item("b")], away, ledger, after: 1, phones: [phone, tablet])
        #expect(result.pushes.map(\.phone.id) == ["tablet", "tablet"])
        #expect(result.nextCheck == at(PushPolicy.rateLimitDelay))
    }

    @Test func rateLimitedItemHandledMeanwhileIsNotRetried() throws {
        let handled = decide([], away, try pushed(rateLimited).ledger, after: 1)
        #expect(handled.withdrawals.isEmpty && handled.nextCheck == nil)
        #expect(decide([], away, handled.ledger, after: PushPolicy.rateLimitDelay).pushes.isEmpty)
    }

    @Test func misconfigurationIsRetriedOnlyWithOtherSettings() throws {
        let (notice, ledger) = try pushed(misconfigured)
        let unchanged = decide([item()], away, ledger, after: 86_400)
        #expect(unchanged.pushes.isEmpty && unchanged.nextCheck == nil)
        #expect(decide([item()], away, ledger, after: 1, configuration: "fixed").pushes.map(\.notice) == [notice])
    }

    @Test func settingsChangedWhileSendingStillAllowARetry() throws {
        let sending = decide([item()], away)
        var changed = decide([item()], away, sending.ledger, after: 1, configuration: "fixed")
        #expect(changed.pushes.isEmpty)
        changed.ledger.settle(try #require(sending.pushes.first), outcome: misconfigured, now: at(2))
        #expect(decide([item()], away, changed.ledger, after: 2, configuration: "fixed").pushes.count == 1)
    }

    @Test func deadTokenGetsNothingUntilThePhoneRegistersAgain() throws {
        let (notice, ledger) = try pushed(deadToken)
        let same = decide([item(), item("b")], away, ledger, after: 86_400)
        #expect(same.pushes.isEmpty && same.nextCheck == nil)

        let newToken = Self.makePhone("phone", token: "cc", registered: 5)
        #expect(decide([item()], away, ledger, after: 10, phones: [newToken]).pushes == [
            PushPolicy.Push(itemID: "a", notice: notice, need: .decision, phone: newToken),
        ])
        // iOS may hand out the same token again, and Apple then takes it.
        #expect(decide([item()], away, ledger, after: 10, phones: [Self.makePhone("phone", token: "aa", registered: 5)]).pushes.count == 1)
        // The token was fine if it went to the wrong server.
        #expect(decide([item()], away, ledger, after: 10, configuration: "production").pushes.count == 1)
    }

    @Test func deadTokenIsNotRetriedInALoopWhenItWasRegisteredBeforeThePush() throws {
        let since = PushOutcome.deviceTokenInvalid("Unregistered", since: at(-5000))
        #expect(decide([item()], away, try pushed(since).ledger, after: 1).pushes.isEmpty)
    }

    @Test func pushThatNeverLeftTheMacIsRetriedAfterAPause() throws {
        let (notice, ledger) = try pushed(notSent)
        let waiting = decide([item()], away, ledger)
        #expect(waiting.pushes.isEmpty)
        #expect(waiting.nextCheck == at(PushPolicy.notSentDelay))
        #expect(decide([item()], away, waiting.ledger, after: PushPolicy.notSentDelay).pushes.map(\.notice) == [notice])
    }

    @Test func shorterPauseDoesNotCutARateLimitShort() throws {
        var decision = decide([item(), item("b")], away)
        try #require(decision.pushes.count == 2)
        decision.ledger.settle(decision.pushes[0], outcome: rateLimited, now: start)
        decision.ledger.settle(decision.pushes[1], outcome: notSent, now: start)
        #expect(decide([item(), item("b")], away, decision.ledger, after: 60).nextCheck == at(PushPolicy.rateLimitDelay))
    }

    @Test func retryingOnePhoneLeavesTheOtherAlone() throws {
        for reached in [accepted, unknown] {
            for failure in [rateLimited, misconfigured, deadToken, notSent] {
                var decision = decide([item()], away, phones: [phone, tablet])
                try #require(decision.pushes.map(\.phone.id) == ["phone", "tablet"])
                decision.ledger.settle(decision.pushes[0], outcome: reached, now: start)
                decision.ledger.settle(decision.pushes[1], outcome: failure, now: start)

                let retry = decide([item()], away, decision.ledger, after: 3600,
                                   phones: [phone, Self.makePhone("tablet", token: "bb", registered: 5)], configuration: "fixed")
                #expect(retry.pushes.map(\.phone.id) == ["tablet"])
                // Only the phone that may show it is asked to take it down.
                #expect(decide([], away, decision.ledger, phones: [phone, tablet]).withdrawals.map(\.phone.id) == ["phone"])
            }
        }
    }

    // MARK: Withdrawing

    @Test func withdrawsOnceAfterAPushedItemIsHandledEvenAtTheMac() throws {
        for outcome in [accepted, unknown] {
            let (notice, ledger) = try pushed(outcome)
            let handled = decide([], atMac, ledger)
            #expect(handled.withdrawals == [PushPolicy.Withdrawal(notice: notice, phone: phone)])
            #expect(handled.pushes.isEmpty && handled.nextCheck == nil)
            #expect(decide([], atMac, handled.ledger, after: 1).withdrawals.isEmpty)
            #expect(decide([], atMac, handled.ledger, after: 60).withdrawals.isEmpty)
        }
    }

    @Test func withdrawalGoesToThePhonesCurrentToken() throws {
        let moved = Self.makePhone("phone", token: "cc", registered: 5)
        #expect(decide([], away, try pushed().ledger, after: 10, phones: [moved]).withdrawals.map(\.phone) == [moved])
    }

    @Test func withdrawsWhenTheItemNoLongerNeedsTheUser() throws {
        let (notice, ledger) = try pushed()
        #expect(decide([item(need: nil)], away, ledger).withdrawals.map(\.notice) == [notice])
    }

    @Test func doesNotWithdrawWhatAppleTurnedDown() throws {
        for outcome in [rateLimited, misconfigured, deadToken, notSent] {
            #expect(decide([], away, try pushed(outcome).ledger).withdrawals.isEmpty)
        }
    }

    @Test func itemHandledWhileSendingIsWithdrawnOnceTheResultIsIn() throws {
        let sending = decide([item()], away)
        let push = try #require(sending.pushes.first)
        var handled = decide([], away, sending.ledger)
        #expect(handled.withdrawals.isEmpty)
        handled.ledger.settle(push, outcome: accepted, now: start)
        #expect(decide([], away, handled.ledger).withdrawals.map(\.notice) == [push.notice])
    }

    // MARK: Reused IDs

    @Test func nextQuestionUnderTheSameIDIsPushedAtTheReturnedTime() throws {
        let (notice, ledger) = try pushed()
        let handled = decide([], away, ledger, after: 10)
        #expect(handled.nextCheck == nil)

        let askedAgain = decide([item()], away, handled.ledger, after: 11)
        #expect(askedAgain.pushes.isEmpty)
        let check = try #require(askedAgain.nextCheck)
        #expect(check == at(10 + PushPolicy.handledCooldown))

        // Nothing else has changed: the returned time alone has to lead to the push.
        let next = decide([item()], away, askedAgain.ledger, after: check.timeIntervalSince(start))
        #expect(next.pushes.count == 1)
        #expect(next.pushes.first?.notice != notice)
    }

    @Test func nextQuestionWaitsForAnEarlierPushStillBeingSent() throws {
        let sending = decide([item()], away)
        let first = try #require(sending.pushes.first)
        let handled = decide([], away, sending.ledger, after: 1)
        var askedAgain = decide([item()], away, handled.ledger, after: 100)
        #expect(askedAgain.pushes.isEmpty)
        askedAgain.ledger.settle(first, outcome: accepted, now: at(101))
        let next = decide([item()], away, askedAgain.ledger, after: 101)
        #expect(next.withdrawals.map(\.notice) == [first.notice])
        #expect(next.pushes.count == 1 && next.pushes.first?.notice != first.notice)
    }

    // MARK: Next check

    @Test func nextCheckIsWhenEveryReasonToWaitHasPassed() throws {
        let handled = decide([], atMac, try pushed().ledger, after: 10)
        // The cooldown ends at 40 seconds, but the Mac only counts as idle at 120.
        #expect(decide([item()], atMac, handled.ledger, after: 11).nextCheck == at(120))
    }

    @Test func nextCheckIsTheEarliestAcrossPhones() throws {
        var decision = decide([item()], away, phones: [phone, tablet])
        try #require(decision.pushes.count == 2)
        decision.ledger.settle(decision.pushes[0], outcome: rateLimited, now: start)
        decision.ledger.settle(decision.pushes[1], outcome: notSent, now: start)
        #expect(decide([item()], away, decision.ledger, phones: [phone, tablet]).nextCheck == at(PushPolicy.notSentDelay))
    }

    @Test func noNextCheckWhenNothingIsWaiting() throws {
        #expect(decide([], atMac).nextCheck == nil)
        #expect(decide([item()], atMac, phones: []).nextCheck == nil)
        #expect(decide([item()], away).nextCheck == nil)
        #expect(decide([item()], away, try pushed().ledger, after: 5).nextCheck == nil)
    }
}
