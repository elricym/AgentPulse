import Foundation
import XCTest
@testable import AgentPulse

final class NativeSessionListTests: XCTestCase {
    private let rows = [
        NativeSession(id: "a", provider: "codex", nativeID: "019f-aaaa", cwd: "/work/atlas-web", title: "拆分登录页", updatedAt: Date()),
        NativeSession(id: "b", provider: "claude", nativeID: "c1a0-bbbb", cwd: "/work/billing", title: "Check refunds", updatedAt: Date()),
    ]

    func testSearchCoversTitleFolderAgentAndID() {
        XCTAssertEqual(rows.matching("登录").map(\.id), ["a"])
        XCTAssertEqual(rows.matching("BILLING").map(\.id), ["b"])
        XCTAssertEqual(rows.matching("codex").map(\.id), ["a"])
        XCTAssertEqual(rows.matching("c1a0").map(\.id), ["b"])
        XCTAssertEqual(rows.matching("nothing"), [])
    }

    func testBlankSearchKeepsEveryRowInOrder() {
        XCTAssertEqual(rows.matching("  \n").map(\.id), ["a", "b"])
    }

    func testIslandPagesStartWithDecisions() {
        XCTAssertEqual(IslandTab.allCases, [.focus, .inbox, .sessions])
        XCTAssertEqual(IslandTab.inbox.title, "Inbox")
    }
}
