import XCTest
@testable import AgentPulse

/// Host apps (ChatGPT/Codex "suggested next message") run hidden helper turns through the same
/// hooks. They fire UserPromptSubmit but never Stop, so they must never count as "进行中".
final class AppGeneratedSessionTests: XCTestCase {
    private let helperPrompt = "This is an app-generated request for a suggested next user message. The user did not write this message."

    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".agent-pulse/sessions"),
                                                withIntermediateDirectories: true)
        return home
    }

    private func runReporter(home: URL, event: String, payload: [String: Any]) throws {
        let script = home.appendingPathComponent("hook-report.py")
        try HookManager.reporterScriptSource.write(to: script, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", script.path, "--agent", "codex", "--event", event]
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = home.path
        env.removeValue(forKey: "AGENT_PULSE_MASTER")
        process.environment = env
        let stdin = Pipe()
        process.standardInput = stdin
        process.standardOutput = Pipe()
        try process.run()
        stdin.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: payload))
        try stdin.fileHandleForWriting.close()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func sessionFiles(_ home: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent(".agent-pulse/sessions").path)
            .filter { $0.hasSuffix(".json") }
    }

    func testReporterNeverWritesCardForAppGeneratedTurn() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let cwd = home.path

        try runReporter(home: home, event: "UserPromptSubmit",
                        payload: ["session_id": "helper", "cwd": cwd, "prompt": helperPrompt])
        XCTAssertEqual(try sessionFiles(home), [])

        // Later events of the same hidden session stay suppressed (no stray done card or Master gate).
        try runReporter(home: home, event: "PreToolUse",
                        payload: ["session_id": "helper", "cwd": cwd, "tool_name": "shell"])
        XCTAssertEqual(try sessionFiles(home), [])

        // A real user turn still produces a running card.
        try runReporter(home: home, event: "UserPromptSubmit",
                        payload: ["session_id": "real", "cwd": cwd, "prompt": "修一下登录页"])
        XCTAssertEqual(try sessionFiles(home), ["codex-real.json"])
    }

    func testReporterIgnoresClaudeCompletedTurnReminder() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }

        try runReporter(home: home, event: "UserPromptSubmit", payload: [
            "session_id": "claude-finished",
            "cwd": home.path,
            "prompt": "<system-reminder> The session finished a turn on branch claude/example."
        ])

        XCTAssertEqual(try sessionFiles(home), [])
    }

    func testIngestorDropsAppGeneratedFilesFromOlderHook() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = home.appendingPathComponent(".agent-pulse/sessions")

        func write(_ id: String, prompt: String) throws {
            let record: [String: Any] = ["id": id, "agent": "codex", "status": "thinking",
                                         "event": "UserPromptSubmit", "lastUserPrompt": prompt,
                                         "summary": String(prompt.prefix(84)), "updatedAt": 1]
            try JSONSerialization.data(withJSONObject: record).write(to: dir.appendingPathComponent("\(id).json"))
        }
        try write("codex-helper", prompt: helperPrompt)
        try write("codex-real", prompt: "修一下登录页")

        let ingestor = EventIngestor(baseDirectory: home.appendingPathComponent(".agent-pulse"))
        XCTAssertEqual(ingestor.loadAllPayloads().map(\.id), ["codex-real"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("codex-helper.json").path))
    }
}
