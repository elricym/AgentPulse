import Foundation

/// Facts read from the tail of a Codex rollout JSONL, used to settle hook sessions whose Stop never arrived.
struct CodexRolloutSnapshot: Equatable {
    enum Lifecycle: Equatable {
        case started
        case completed
        case aborted
    }

    /// Latest root-turn lifecycle event (`task_started` / `task_complete` / `turn_aborted`) in the tail window.
    var lastLifecycle: Lifecycle?
    var lastLifecycleAt: Date?
    /// A tool call after the latest `task_started` still has no output line.
    var pendingToolCall: Bool
    /// File modification time: the last moment Codex wrote anything to this thread.
    var lastWriteAt: Date?
    /// Codex archived (`~/.codex/archived_sessions`) or zstd-compressed the rollout: the thread is no longer live.
    var archived: Bool

    static let archivedThread = CodexRolloutSnapshot(
        lastLifecycle: nil,
        lastLifecycleAt: nil,
        pendingToolCall: false,
        lastWriteAt: nil,
        archived: true
    )
}

/// Decides whether an active Codex hook session has actually ended.
///
/// `codex app-server` hosts every VS Code / desktop Codex thread in one long-lived process, so a missed
/// Stop can neither be recovered by the dead-PID check nor by the PID-less timeout. Transcript evidence
/// comes first; quiet-time decay is only a fallback and is deliberately generous so long reasoning or a
/// long-running tool is not cut off.
enum CodexTurnSettlement {
    /// No rollout write and no hook update for this long while reasoning means the turn is gone.
    static let quietThinkingLimit: TimeInterval = 15 * 60
    /// A tool call that has not returned may legitimately run for a long time (builds, test suites).
    static let quietToolLimit: TimeInterval = 60 * 60
    /// A completion this recent still shows as "done"; older ones settle quietly to idle.
    static let recentCompletionWindow: TimeInterval = 300

    static func settle(
        status: AgentStatus,
        hookUpdatedAt: Date,
        now: Date,
        rollout: CodexRolloutSnapshot?,
        sharesHostPID: Bool
    ) -> AgentStatus {
        guard status.isActive else { return status }

        if let rollout {
            if rollout.archived { return .idle }

            // A terminal event only closes the hook's turn when it was written after the hook update;
            // an older one belongs to the previous turn while the new `task_started` is still in flight.
            if let lifecycle = rollout.lastLifecycle,
               lifecycle != .started,
               let endedAt = rollout.lastLifecycleAt,
               endedAt >= hookUpdatedAt {
                if lifecycle == .completed, now.timeIntervalSince(endedAt) < recentCompletionWindow {
                    return .done
                }
                return .idle
            }

            let lastSign = max(hookUpdatedAt, rollout.lastWriteAt ?? hookUpdatedAt)
            let limit = (rollout.pendingToolCall || status == .tool) ? quietToolLimit : quietThinkingLimit
            return now.timeIntervalSince(lastSign) > limit ? .idle : status
        }

        // Without a transcript only a shared host PID needs this fallback: a private CLI PID is still
        // covered by the dead-process check, and PID-less records by the existing timeout.
        guard sharesHostPID else { return status }
        let limit = status == .tool ? quietToolLimit : quietThinkingLimit
        return now.timeIntervalSince(hookUpdatedAt) > limit ? .idle : status
    }

    // MARK: - Hook records (the entry `StateStore.reconcile()` uses)

    /// PIDs carrying two or more Codex hook records: the shared `codex app-server` host.
    static func sharedHostPIDs(in payloads: [HookSessionPayload]) -> Set<Int32> {
        var usage: [Int32: Int] = [:]
        for payload in payloads where payload.agent.lowercased() == AgentKind.codex.rawValue {
            if let pid = payload.pid, pid > 0 { usage[pid, default: 0] += 1 }
        }
        return Set(usage.filter { $0.value > 1 }.keys)
    }

    /// Settles one Codex hook record whose status has already passed the older-hook and dead-PID checks.
    static func settle(
        payload: HookSessionPayload,
        status: AgentStatus,
        transcriptPath: String?,
        sharedHostPIDs: Set<Int32>,
        now: Date,
        probe: CodexRolloutProbe
    ) -> AgentStatus {
        guard status.isActive else { return status }
        return settle(
            status: status,
            hookUpdatedAt: Date(timeIntervalSince1970: payload.updatedAt),
            now: now,
            rollout: probe.snapshot(path: transcriptPath),
            sharesHostPID: payload.pid.map(sharedHostPIDs.contains) ?? false
        )
    }

    // MARK: - Rollout parsing

    static let tailWindowBytes: UInt64 = 256 * 1024

    private static let markers = [
        "\"task_started\"", "\"task_complete\"", "\"turn_aborted\"",
        "_call\"", "_call_output\"",
    ]

    private static let fractionalFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let plainFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parseTimestamp(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return fractionalFormatter.date(from: raw) ?? plainFormatter.date(from: raw)
    }

    /// Parses a JSONL tail window. `droppedFirstLine` drops a record the window cut through.
    static func parseTail(_ data: Data, droppedFirstLine: Bool, lastWriteAt: Date?) -> CodexRolloutSnapshot {
        var lines = data.split(separator: 10, omittingEmptySubsequences: true)[...]
        // A window that starts right after a newline holds no partial record to drop.
        if droppedFirstLine && data.first != 10 { lines = lines.dropFirst() }

        var lifecycle: CodexRolloutSnapshot.Lifecycle?
        var lifecycleAt: Date?
        var openCalls = Set<String>()

        for line in lines {
            guard let text = String(data: line, encoding: .utf8),
                  markers.contains(where: { text.contains($0) }),
                  let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let payload = obj["payload"] as? [String: Any],
                  let type = payload["type"] as? String else { continue }
            let timestamp = parseTimestamp(obj["timestamp"] as? String)

            switch (obj["type"] as? String, type) {
            case ("event_msg", "task_started"), ("event_msg", "task_complete"), ("event_msg", "turn_aborted"):
                // Nested (sub-agent) turns report their own lifecycle; only the root turn ends the session turn.
                if let root = payload["root_turn_id"] as? String,
                   let turn = payload["turn_id"] as? String,
                   root != turn { continue }
                switch type {
                case "task_started":
                    lifecycle = .started
                    openCalls.removeAll()
                case "task_complete":
                    lifecycle = .completed
                default:
                    lifecycle = .aborted
                }
                lifecycleAt = timestamp
            case ("response_item", let kind) where kind.hasSuffix("_call_output"):
                if let id = payload["call_id"] as? String { openCalls.remove(id) }
            case ("response_item", let kind) where kind.hasSuffix("_call"):
                if let id = payload["call_id"] as? String { openCalls.insert(id) }
            default:
                continue
            }
        }

        return CodexRolloutSnapshot(
            lastLifecycle: lifecycle,
            lastLifecycleAt: lifecycleAt,
            pendingToolCall: lifecycle != .completed && lifecycle != .aborted && !openCalls.isEmpty,
            lastWriteAt: lastWriteAt,
            archived: false
        )
    }
}

/// Reads `CodexRolloutSnapshot`s from disk, cached by `(size, mtime)` so the 1 s reconcile tick stays cheap.
final class CodexRolloutProbe: @unchecked Sendable {
    private struct Cached {
        let size: UInt64
        let modifiedAt: Date
        let snapshot: CodexRolloutSnapshot
    }

    private let archiveDirectory: URL
    private let lock = NSLock()
    private var cache: [String: Cached] = [:]

    init(archiveDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".codex/archived_sessions", isDirectory: true)) {
        self.archiveDirectory = archiveDirectory
    }

    /// Where a rollout ends up once Codex stops writing it: moved into `archived_sessions`, and/or
    /// zstd-compressed to `.jsonl.zst` (in place under `sessions/` or inside the archive).
    static func sealedCandidates(for path: String, archiveDirectory: URL) -> [String] {
        let name = URL(fileURLWithPath: path).lastPathComponent
        let archived = archiveDirectory.appendingPathComponent(name).path
        var candidates = [archived, archived + ".zst"]
        if !path.hasSuffix(".zst") { candidates.append(path + ".zst") }
        return candidates
    }

    /// Returns nil when no rollout evidence exists (no path, or the file is gone and was neither
    /// archived nor compressed).
    func snapshot(path: String?) -> CodexRolloutSnapshot? {
        guard let path, !path.isEmpty else { return nil }
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              let size = attrs[.size] as? UInt64,
              let modifiedAt = attrs[.modificationDate] as? Date else {
            return Self.sealedCandidates(for: path, archiveDirectory: archiveDirectory)
                .contains(where: fm.fileExists(atPath:)) ? .archivedThread : nil
        }

        // A compressed rollout is sealed; Codex never appends to it.
        if path.hasSuffix(".zst") { return .archivedThread }

        lock.lock()
        if let cached = cache[path], cached.size == size, cached.modifiedAt == modifiedAt {
            lock.unlock()
            return cached.snapshot
        }
        lock.unlock()

        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let start = size > CodexTurnSettlement.tailWindowBytes ? size - CodexTurnSettlement.tailWindowBytes : 0
        do { try handle.seek(toOffset: start) } catch { return nil }
        let data = (try? handle.readToEnd()) ?? Data()
        let snapshot = CodexTurnSettlement.parseTail(data, droppedFirstLine: start > 0, lastWriteAt: modifiedAt)

        lock.lock()
        cache[path] = Cached(size: size, modifiedAt: modifiedAt, snapshot: snapshot)
        lock.unlock()
        return snapshot
    }
}
