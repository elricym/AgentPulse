import Foundation
import XCTest
@testable import AgentPulse

final class NativeDraftTests: XCTestCase {
    func testDefiniteFailureRestoresOnlyAnUnchangedReplyDraft() {
        for state in ["失败", NativeSession.unsent, "结果未知", "已完成", "已停止"] {
            for edit in [nil, "新草稿", ""] as [String?] {
                var drafts = NativeReplyDrafts()
                var row = NativeSession(id: "one", provider: "codex", cwd: "/test", title: "会话", updatedAt: Date())
                drafts["one"] = "原始文本"
                drafts["two"] = "其他会话的文本"
                drafts.submitted("one", sessionID: "one")
                row.busy = true
                drafts.reconcile([row])
                XCTAssertEqual(drafts["one"], "")

                if let edit { drafts["one"] = edit }
                row.busy = false
                row.state = state
                row.error = state == "已完成" ? nil : "error"
                drafts.reconcile([row])
                let restores = state == "失败" || state == NativeSession.unsent
                let expected = edit ?? (restores ? "原始文本" : "")
                XCTAssertEqual(drafts["one"], expected, state)
                XCTAssertEqual(drafts["two"], "其他会话的文本")

                // A later failure from another client cannot resurrect a previous submission.
                row.state = "失败"
                row.error = "other"
                drafts.reconcile([row])
                XCTAssertEqual(drafts["one"], expected, state)
            }
        }
    }
}
