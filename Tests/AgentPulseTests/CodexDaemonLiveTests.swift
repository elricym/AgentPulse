import Foundation
import XCTest
@testable import AgentPulse

/// Driven by scripts/verify-codex-daemon.py, which owns the isolated Codex server, its terminal UI and a fake model.
@MainActor final class CodexDaemonLiveTests: XCTestCase {
    func testReplyThroughSharedDaemon() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let home = env["PULSE_DAEMON_LAB"], let id = env["PULSE_DAEMON_THREAD"],
              let text = env["PULSE_DAEMON_TEXT"], let expected = env["PULSE_DAEMON_EXPECT"] else {
            throw XCTSkip("Run scripts/verify-codex-daemon.py")
        }
        let root = URL(fileURLWithPath: home)
        let history = NativeHistory(home: root, environment: ["CODEX_HOME": home])
        let daemon = CodexDaemon(socket: home + "/app-server-control/app-server-control.sock")
        let native = NativeSessions(directory: root.appendingPathComponent("pulse"), history: history, daemon: daemon)
        let key = "codex-" + id
        native.watch(key)
        var row: NativeSession?
        for _ in 0..<50 where row?.daemon == nil {
            await native.reload()
            row = native.sessions.first { $0.id == key }
            try await Task.sleep(for: .milliseconds(100))
        }
        let session = try XCTUnwrap(row)
        print("LAB before state=\(session.state) canReply=\(session.canReply) joins=\(session.openTurn != nil) progress=\(native.progress(session)) access=\(session.inheritedAccess ?? "-")")

        if env["PULSE_DAEMON_OLD_PATH"] == "1" {
            do {
                try await NativeRunner.run(provider: "codex", cwd: session.cwd, sessionID: id, prompt: text, model: nil) { _ in }
                XCTFail("The daemon should hold the writer lock")
            } catch { XCTAssertEqual(error as? NativeRunner.Failure, .busy) }
        }
        var outcome = "sent"
        do {
            try native.send(provider: "codex", cwd: session.cwd, sessionID: key, prompt: text)
            try Data().write(to: root.appendingPathComponent("submitted"))
            let started = Date()
            for _ in 0..<300 {
                try await Task.sleep(for: .milliseconds(100))
                guard let now = native.sessions.first(where: { $0.id == key }), !now.busy else { continue }
                if let error = now.error { outcome = error }
                print(String(format: "LAB settled after %.1fs", Date().timeIntervalSince(started)))
                break
            }
        } catch { outcome = error.localizedDescription }
        print("LAB outcome=\(outcome)")
        XCTAssertTrue(outcome.contains(expected), outcome)
    }
}
