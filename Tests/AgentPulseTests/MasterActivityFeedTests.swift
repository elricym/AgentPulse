import XCTest
@testable import AgentPulse

final class MasterActivityFeedTests: XCTestCase {
    private func session(_ id: String, _ status: AgentStatus, startedAt: Date = .distantPast) -> AgentSession {
        AgentSession(id: id, agent: .codex, status: status, source: .demo,
                     projectName: "shared", startedAt: startedAt, updatedAt: Date())
    }

    private func entry(_ id: String, _ kind: String = "stop") -> MasterFeedEntry {
        let card = MasterDecisionCard(id: id + kind, createdAt: Date(), updatedAt: Date(),
            sessionID: id, projectName: "shared", eventKind: kind, headline: id, state: .resolved)
        return MasterFeedEntry(card: card, folded: [])
    }

    func testPendingTakesPriorityAndWaitingIsSeparate() {
        let feed = MasterActivityFeed(sessions: [
            session("a", .waiting), session("b", .waiting), session("c", .thinking),
            session("d", .tool), session("e", .idle), session("f", .error)
        ], pending: [entry("a")], timeline: [])
        XCTAssertEqual(feed.waiting.map(\.session.id), ["b"])
        XCTAssertEqual(feed.running.map(\.session.id), ["d", "c"])
    }

    func testNewestSessionStartsEachGroup() {
        let now = Date()
        let feed = MasterActivityFeed(sessions: [
            session("old", .tool, startedAt: now.addingTimeInterval(-600)), session("new", .tool, startedAt: now),
            session("asked first", .waiting, startedAt: now.addingTimeInterval(-60)), session("asked last", .waiting, startedAt: now)
        ], pending: [], timeline: [])
        XCTAssertEqual(feed.running.map(\.session.id), ["new", "old"])
        XCTAssertEqual(feed.waiting.map(\.session.id), ["asked last", "asked first"])
    }

    func testCardsSortByCreationAndKeepTheLaterOfATieFirst() {
        func card(_ id: String, _ created: TimeInterval, updated: TimeInterval) -> MasterDecisionCard {
            MasterDecisionCard(id: id, createdAt: Date(timeIntervalSince1970: created), updatedAt: Date(timeIntervalSince1970: updated),
                               projectName: "shared", eventKind: "stop", headline: id, state: .resolved)
        }
        let cards = [card("b", 200, updated: 200), card("a", 100, updated: 900), card("c", 300, updated: 300), card("d", 300, updated: 300)]
        XCTAssertEqual(cards.newestFirst().map(\.id), ["d", "c", "b", "a"])
    }

    func testTimelineSplitsByDayWithoutSavedDividers() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let midnight = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 24)))
        func entry(_ id: String, _ offset: TimeInterval, _ kind: String = "stop") -> MasterFeedEntry {
            let date = midnight.addingTimeInterval(offset)
            return MasterFeedEntry(card: MasterDecisionCard(id: id, createdAt: date, updatedAt: date,
                projectName: "shared", eventKind: kind, headline: id, state: .resolved), folded: [])
        }
        let feed = MasterActivityFeed(sessions: [], pending: [], timeline: [
            entry("noon", 43_200), entry("divider", 60, "day_divider"), entry("early", 1), entry("late", -1)
        ])
        let days = feed.timeline.byDay(calendar: calendar, \.card.createdAt)
        XCTAssertEqual(days.map(\.date), [midnight, midnight.addingTimeInterval(-86_400)])
        XCTAssertEqual(days.map { $0.items.map(\.id) }, [["noon", "early"], ["late"]])
    }

    func testArchivedSessionsStayOutOfBothSections() {
        let feed = MasterActivityFeed(sessions: [session("a", .tool), session("b", .waiting)],
                                      pending: [], timeline: []) { _ in true }
        XCTAssertTrue(feed.waiting.isEmpty)
        XCTAssertTrue(feed.running.isEmpty)
    }

    func testLiveSessionFoldsHistoryUntilCompletion() {
        let head = entry("a").card
        let older = entry("a", "question").card
        let note = entry("a", "master_note")
        let timeline = [note, MasterFeedEntry(card: head, folded: [older]), entry("b")]
        let live = MasterActivityFeed(sessions: [session("a", .tool)], pending: [], timeline: timeline)
        XCTAssertEqual(live.running.first?.history, [head, older])
        XCTAssertEqual(live.timeline.map(\.id), [note.id, timeline[2].id])
        let done = MasterActivityFeed(sessions: [session("a", .done)], pending: [], timeline: timeline)
        XCTAssertTrue(done.running.isEmpty)
        XCTAssertEqual(done.timeline, timeline)
    }
}
