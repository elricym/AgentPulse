import Foundation
import XCTest
@testable import AgentPulse

final class CodexTurnSettlementTests: XCTestCase {
    private let hookAt = Date(timeIntervalSince1970: 1_797_842_434)

    private func snapshot(
        _ lifecycle: CodexRolloutSnapshot.Lifecycle?,
        at offset: TimeInterval? = nil,
        pendingTool: Bool = false,
        lastWrite: TimeInterval = 0
    ) -> CodexRolloutSnapshot {
        CodexRolloutSnapshot(
            lastLifecycle: lifecycle,
            lastLifecycleAt: offset.map { hookAt.addingTimeInterval($0) },
            pendingToolCall: pendingTool,
            lastWriteAt: hookAt.addingTimeInterval(lastWrite),
            archived: false
        )
    }

    private func settle(
        _ status: AgentStatus = .thinking,
        after elapsed: TimeInterval,
        rollout: CodexRolloutSnapshot?,
        shared: Bool = true
    ) -> AgentStatus {
        CodexTurnSettlement.settle(
            status: status,
            hookUpdatedAt: hookAt,
            now: hookAt.addingTimeInterval(elapsed),
            rollout: rollout,
            sharesHostPID: shared
        )
    }

    // MARK: - Decision

    func testTerminalEventAfterHookEndsTurn() {
        XCTAssertEqual(settle(after: 60, rollout: snapshot(.completed, at: 30, lastWrite: 30)), .done)
        XCTAssertEqual(settle(after: 900, rollout: snapshot(.completed, at: 30, lastWrite: 30)), .idle)
        XCTAssertEqual(settle(.tool, after: 60, rollout: snapshot(.aborted, at: 30, lastWrite: 30)), .idle)
    }

    func testPreviousTurnCompletionDoesNotEndNewPrompt() {
        // Hook saw the new prompt; rollout still ends with the previous turn's task_complete.
        XCTAssertEqual(settle(after: 5, rollout: snapshot(.completed, at: -40, lastWrite: -40)), .thinking)
    }

    func testArchivedThreadEndsTurn() {
        XCTAssertEqual(settle(after: 1, rollout: .archivedThread), .idle)
    }

    func testLongReasoningSurvivesUntilQuietLimit() {
        let rollout = snapshot(.started, at: 0, lastWrite: 600)
        XCTAssertEqual(settle(after: 600 + CodexTurnSettlement.quietThinkingLimit - 1, rollout: rollout), .thinking)
        XCTAssertEqual(settle(after: 600 + CodexTurnSettlement.quietThinkingLimit + 1, rollout: rollout), .idle)
    }

    func testPendingToolGetsLongerQuietLimit() {
        let rollout = snapshot(.started, at: 0, pendingTool: true, lastWrite: 10)
        XCTAssertEqual(settle(after: CodexTurnSettlement.quietThinkingLimit + 60, rollout: rollout), .thinking)
        XCTAssertEqual(settle(after: CodexTurnSettlement.quietToolLimit + 60, rollout: rollout), .idle)
        // Hook already says a tool runs even if the rollout window missed the call line.
        let noPending = snapshot(.started, at: 0, lastWrite: 10)
        XCTAssertEqual(settle(.tool, after: CodexTurnSettlement.quietThinkingLimit + 60, rollout: noPending), .tool)
    }

    func testRecentHookUpdateKeepsTurnAliveEvenIfRolloutIsOld() {
        let rollout = snapshot(.started, at: -3600, lastWrite: -3600)
        XCTAssertEqual(settle(after: 120, rollout: rollout), .thinking)
    }

    func testSharedPIDFallbackWithoutTranscript() {
        XCTAssertEqual(settle(after: CodexTurnSettlement.quietThinkingLimit - 1, rollout: nil), .thinking)
        XCTAssertEqual(settle(after: CodexTurnSettlement.quietThinkingLimit + 1, rollout: nil), .idle)
        XCTAssertEqual(settle(.tool, after: CodexTurnSettlement.quietThinkingLimit + 1, rollout: nil), .tool)
        XCTAssertEqual(settle(.tool, after: CodexTurnSettlement.quietToolLimit + 1, rollout: nil), .idle)
    }

    func testPrivatePIDWithoutTranscriptIsLeftToProcessCheck() {
        XCTAssertEqual(settle(after: 6 * 3600, rollout: nil, shared: false), .thinking)
    }

    func testNonActiveStatusesAreUntouched() {
        XCTAssertEqual(settle(.waiting, after: 6 * 3600, rollout: .archivedThread), .waiting)
        XCTAssertEqual(settle(.done, after: 6 * 3600, rollout: nil), .done)
    }

    // MARK: - Rollout parsing

    private func line(_ ts: String, _ type: String, _ payload: [String: Any]) -> String {
        let obj: [String: Any] = ["timestamp": ts, "type": type, "payload": payload]
        let data = try! JSONSerialization.data(withJSONObject: obj)
        return String(data: data, encoding: .utf8)!
    }

    func testParseTailTracksRootLifecycleAndPendingCalls() {
        let raw = [
            line("2026-12-21T08:40:34.184Z", "event_msg", ["type": "task_started", "turn_id": "t1"]),
            line("2026-12-21T08:41:00.000Z", "response_item", ["type": "function_call", "call_id": "c1"]),
            line("2026-12-21T08:41:01.000Z", "response_item", ["type": "function_call_output", "call_id": "c1"]),
            line("2026-12-21T08:41:02.000Z", "response_item", ["type": "custom_tool_call", "call_id": "c2"]),
            // A nested sub-agent turn finishing must not end the root turn.
            line("2026-12-21T08:41:03.000Z", "event_msg", ["type": "task_complete", "turn_id": "sub", "root_turn_id": "t1"]),
        ].joined(separator: "\n")

        let snap = CodexTurnSettlement.parseTail(Data(raw.utf8), droppedFirstLine: false, lastWriteAt: nil)
        XCTAssertEqual(snap.lastLifecycle, .started)
        XCTAssertEqual(snap.lastLifecycleAt, CodexTurnSettlement.parseTimestamp("2026-12-21T08:40:34.184Z"))
        XCTAssertTrue(snap.pendingToolCall)
        XCTAssertFalse(snap.archived)
    }

    func testParseTailSeesAbortAfterResume() {
        // Shape of the stuck sample: prompt, interrupt, resume, interrupt again; Stop hook never fired.
        let raw = [
            "{\"partial\": \"cut by the window\"}garbage",
            line("2026-12-21T08:40:34.184Z", "event_msg", ["type": "task_started", "turn_id": "a"]),
            line("2026-12-21T08:46:10.943Z", "event_msg", ["type": "turn_aborted", "turn_id": "a", "root_turn_id": "a", "reason": "interrupted"]),
            line("2026-12-21T08:46:12.626Z", "event_msg", ["type": "task_started", "turn_id": "b"]),
            line("2026-12-21T08:46:20.000Z", "response_item", ["type": "function_call", "call_id": "c9"]),
            line("2026-12-21T08:48:03.633Z", "event_msg", ["type": "turn_aborted", "turn_id": "b", "root_turn_id": "b", "reason": "interrupted"]),
        ].joined(separator: "\n")

        let snap = CodexTurnSettlement.parseTail(Data(raw.utf8), droppedFirstLine: true, lastWriteAt: nil)
        XCTAssertEqual(snap.lastLifecycle, .aborted)
        XCTAssertFalse(snap.pendingToolCall)

        let hook = Date(timeIntervalSince1970: 1_797_842_434.2412128) // 08:40:34.241Z
        XCTAssertEqual(
            CodexTurnSettlement.settle(status: .thinking, hookUpdatedAt: hook, now: hook.addingTimeInterval(600), rollout: snap, sharesHostPID: true),
            .idle
        )
    }

    // MARK: - Probe

    func testProbeReadsLiveFileAndFallsBackToArchive() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentpulse-codex-settle-\(UUID().uuidString)", isDirectory: true)
        let live = root.appendingPathComponent("sessions", isDirectory: true)
        let archive = root.appendingPathComponent("archived_sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let probe = CodexRolloutProbe(archiveDirectory: archive)
        let name = "rollout-2026-12-20T01-40-08-00000000-0000-7000-8000-000000000001.jsonl"
        let livePath = live.appendingPathComponent(name)

        try (line("2026-12-21T08:40:34.184Z", "event_msg", ["type": "task_started", "turn_id": "a"]) + "\n")
            .write(to: livePath, atomically: true, encoding: .utf8)
        let running = try XCTUnwrap(probe.snapshot(path: livePath.path))
        XCTAssertEqual(running.lastLifecycle, .started)
        XCTAssertNotNil(running.lastWriteAt)

        try FileManager.default.moveItem(at: livePath, to: archive.appendingPathComponent(name))
        XCTAssertEqual(probe.snapshot(path: livePath.path), .archivedThread)

        XCTAssertNil(probe.snapshot(path: live.appendingPathComponent("missing.jsonl").path))
        XCTAssertNil(probe.snapshot(path: nil))
    }

    func testProbeTreatsCompressedRolloutAsSealed() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentpulse-codex-zst-\(UUID().uuidString)", isDirectory: true)
        let live = root.appendingPathComponent("sessions", isDirectory: true)
        let archive = root.appendingPathComponent("archived_sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let probe = CodexRolloutProbe(archiveDirectory: archive)
        let archivedZst = "rollout-2026-12-13T12-22-54-00000000-0000-7000-8000-000000000002.jsonl"
        try Data([0x28, 0xB5, 0x2F, 0xFD]).write(to: archive.appendingPathComponent(archivedZst + ".zst"))
        XCTAssertEqual(probe.snapshot(path: live.appendingPathComponent(archivedZst).path), .archivedThread)

        let inPlaceZst = "rollout-2026-12-13T16-00-00-00000000-0000-7000-8000-000000000003.jsonl"
        try Data([0x28, 0xB5, 0x2F, 0xFD]).write(to: live.appendingPathComponent(inPlaceZst + ".zst"))
        XCTAssertEqual(probe.snapshot(path: live.appendingPathComponent(inPlaceZst).path), .archivedThread)
        XCTAssertEqual(probe.snapshot(path: live.appendingPathComponent(inPlaceZst + ".zst").path), .archivedThread)
    }

    // MARK: - Reconcile integration (shared host PID with mixed records)

    private func payload(
        _ id: String,
        agent: String = "codex",
        status: String,
        pid: Int32?,
        updatedAgo: TimeInterval,
        now: Date,
        transcript: String? = nil
    ) throws -> HookSessionPayload {
        var obj: [String: Any] = [
            "id": id, "agent": agent, "status": status,
            "updatedAt": now.addingTimeInterval(-updatedAgo).timeIntervalSince1970,
        ]
        if let pid { obj["pid"] = pid }
        if let transcript { obj["transcriptPath"] = transcript }
        return try JSONDecoder().decode(HookSessionPayload.self, from: JSONSerialization.data(withJSONObject: obj))
    }

    private func writeRollout(_ url: URL, lines: [String], modifiedAgo: TimeInterval, now: Date) throws {
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-modifiedAgo)], ofItemAtPath: url.path)
    }

    private func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    func testSharedHostPIDMixOnlySettlesFinishedOrLongQuietRecords() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentpulse-codex-mix-\(UUID().uuidString)", isDirectory: true)
        let live = root.appendingPathComponent("sessions", isDirectory: true)
        let archive = root.appendingPathComponent("archived_sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date(timeIntervalSince1970: 1_797_850_000)
        let host: Int32 = 31303
        let think = CodexTurnSettlement.quietThinkingLimit

        // Long reasoning: hook last updated 40 min ago, rollout still being written 1 min ago.
        let reasoning = live.appendingPathComponent("rollout-reasoning.jsonl")
        try writeRollout(reasoning, lines: [
            line(iso(now.addingTimeInterval(-2400)), "event_msg", ["type": "task_started", "turn_id": "r"]),
        ], modifiedAgo: 60, now: now)

        // Long tool call: no rollout write for 30 min but a call is still open.
        let building = live.appendingPathComponent("rollout-building.jsonl")
        try writeRollout(building, lines: [
            line(iso(now.addingTimeInterval(-1900)), "event_msg", ["type": "task_started", "turn_id": "b"]),
            line(iso(now.addingTimeInterval(-1800)), "response_item", ["type": "function_call", "call_id": "make"]),
        ], modifiedAgo: 1800, now: now)

        // New prompt just submitted; the rollout still ends with the previous turn's completion.
        let fresh = live.appendingPathComponent("rollout-fresh.jsonl")
        try writeRollout(fresh, lines: [
            line(iso(now.addingTimeInterval(-90)), "event_msg", ["type": "task_complete", "turn_id": "old"]),
        ], modifiedAgo: 90, now: now)

        // Stuck sample: interrupted after the hook update, then archived compressed.
        let stuckName = "rollout-2026-12-20T01-40-08-00000000-0000-7000-8000-000000000001.jsonl"
        try Data([0x28, 0xB5, 0x2F, 0xFD]).write(to: archive.appendingPathComponent(stuckName + ".zst"))

        // Missed Stop: rollout ends in task_complete written after the hook, 20 min ago.
        let finished = live.appendingPathComponent("rollout-finished.jsonl")
        try writeRollout(finished, lines: [
            line(iso(now.addingTimeInterval(-1300)), "event_msg", ["type": "task_started", "turn_id": "f"]),
            line(iso(now.addingTimeInterval(-1200)), "event_msg", ["type": "task_complete", "turn_id": "f"]),
        ], modifiedAgo: 1200, now: now)

        let payloads = [
            try payload("reasoning", status: "thinking", pid: host, updatedAgo: 2400, now: now, transcript: reasoning.path),
            try payload("building", status: "tool", pid: host, updatedAgo: 1800, now: now, transcript: building.path),
            try payload("fresh", status: "thinking", pid: host, updatedAgo: 5, now: now, transcript: fresh.path),
            try payload("stuck", status: "thinking", pid: host, updatedAgo: 1300, now: now,
                        transcript: live.appendingPathComponent(stuckName).path),
            try payload("finished", status: "thinking", pid: host, updatedAgo: 1300, now: now, transcript: finished.path),
            try payload("noRolloutRecent", status: "thinking", pid: host, updatedAgo: think - 60, now: now),
            try payload("noRolloutTool", status: "tool", pid: host, updatedAgo: think + 600, now: now),
            try payload("noRolloutStale", status: "thinking", pid: host, updatedAgo: think + 60, now: now),
            try payload("waiting", status: "waiting", pid: host, updatedAgo: 7200, now: now),
            // A private CLI PID (one record) and a Claude record on another PID are not a shared host.
            try payload("cli", status: "thinking", pid: 777, updatedAgo: 3 * 3600, now: now),
            try payload("claude", agent: "claude", status: "thinking", pid: 777, updatedAgo: 60, now: now),
        ]

        let shared = CodexTurnSettlement.sharedHostPIDs(in: payloads)
        XCTAssertEqual(shared, [host])

        let probe = CodexRolloutProbe(archiveDirectory: archive)
        var result: [String: AgentStatus] = [:]
        for p in payloads where p.agent == "codex" {
            result[p.id] = CodexTurnSettlement.settle(
                payload: p,
                status: AgentStatus(rawValue: p.status) ?? .thinking,
                transcriptPath: p.transcriptPath,
                sharedHostPIDs: shared,
                now: now,
                probe: probe
            )
        }

        XCTAssertEqual(result, [
            "reasoning": .thinking,
            "building": .tool,
            "fresh": .thinking,
            "stuck": .idle,
            "finished": .idle,
            "noRolloutRecent": .thinking,
            "noRolloutTool": .tool,
            "noRolloutStale": .idle,
            "waiting": .waiting,
            "cli": .thinking,
        ])
        XCTAssertEqual(result.values.filter(\.isActive).count, 6)
    }
}
