import Foundation
import XCTest
@testable import AgentPulse

/// Sends one message to a real T3 Code thread, as a card without a known host does. Point it at a thread made for testing:
/// `PULSE_T3_SESSION=claude-<uuid> PULSE_T3_FOLDER=/path PULSE_T3_TEXT='Reply with OK.' swift test --filter T3ReplyLiveTests`
@MainActor final class T3ReplyLiveTests: XCTestCase {
    func testACardReachesTheThread() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let session = env["PULSE_T3_SESSION"], let folder = env["PULSE_T3_FOLDER"], let text = env["PULSE_T3_TEXT"] else {
            throw XCTSkip("Set PULSE_T3_SESSION, PULSE_T3_FOLDER and PULSE_T3_TEXT")
        }
        let pulse = FileManager.default.temporaryDirectory.appendingPathComponent("t3-live-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: pulse) }
        let card = MasterDecisionCard(id: "live", createdAt: Date(), updatedAt: Date(), isPulseDraft: true, sessionID: session,
                                      agent: session.hasPrefix("codex-") ? .codex : .claude, projectName: "live", eventKind: "stop",
                                      headline: "Send this?", state: .pending, cwd: folder)
        let target = try BackgroundReply(card: card)
        XCTAssertFalse(target.needsOriginalWindow())
        var label: String?
        do {
            try await NativeSessions(directory: pulse).deliver(text, target: target, stillPending: { true }) { label = try? $0.get() }
        } catch { print("LAB refused: \(error)") }
        print("LAB \(label ?? "nothing")")
        XCTAssertNotNil(label)
    }
}
