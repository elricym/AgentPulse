import CoreServices
import Darwin
import Foundation

final class ProcessScanner: @unchecked Sendable {
    struct ScanResult {
        let sessions: [AgentSession]
        let alivePIDs: Set<Int32>
    }

    private let homeDir = FileManager.default.homeDirectoryForCurrentUser
    private let lookbackSeconds: TimeInterval = 20 * 60
    private let fallbackFullRescanInterval: TimeInterval = 300
    private let fallbackNoWatcherInterval: TimeInterval = 15
    private let codexQuickSweepInterval: TimeInterval = 60

    // MARK: - Persistent caches (only accessed on StateStore's serial scanQueue)

    private struct CachedPIDClassification {
        let startSec: UInt64
        let startUsec: UInt64
        let execPath: String
        let agent: AgentKind?
    }

    private struct CachedTailInfo {
        let mtime: TimeInterval
        let fileSize: UInt64
        let info: TailInfo
    }

    private var pidClassCache: [Int32: CachedPIDClassification] = [:]

    private let transcriptWatcher: TranscriptWatcher
    private var hasBootstrappedTranscripts = false
    private var lastFullRescanAt: Date = .distantPast
    private var lastCodexQuickSweepAt: Date = .distantPast

    private var trackedClaudePaths: Set<String> = []
    private var trackedCodexPaths: Set<String> = []
    private var trackedAgyPaths: Set<String> = []

    private var tailInfoCache: [String: CachedTailInfo] = [:]
    private var codexHeadMetaCache: [String: SessionMetadataResolver.CodexHeadMeta] = [:]

    private var claudeProjectsRoot: URL {
        homeDir
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent("projects", isDirectory: true)
    }

    private var codexSessionsRoot: URL {
        homeDir
            .appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true)
    }

    private var agyBrainRoot: URL {
        homeDir
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("antigravity", isDirectory: true)
            .appendingPathComponent("brain", isDirectory: true)
    }

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.transcriptWatcher = TranscriptWatcher(
            claudeRoot: home.appendingPathComponent(".claude/projects", isDirectory: true).resolvingSymlinksInPath().path,
            codexRoot: home.appendingPathComponent(".codex/sessions", isDirectory: true).resolvingSymlinksInPath().path,
            agyRoot: home.appendingPathComponent(".gemini/antigravity/brain", isDirectory: true).resolvingSymlinksInPath().path
        )
        self.transcriptWatcher.startIfNeeded()
    }

    deinit {
        transcriptWatcher.stop()
    }

    func scan() -> ScanResult {
        let now = Date()
        SessionMetadataResolver.shared.warmClaudeDesktopCacheIfNeeded()
        SessionMetadataResolver.shared.warmCodexCacheIfNeeded()
        let (processEntries, alivePIDs) = scanProcesses()

        // 1. Transcript-based read-only scanning (FSEvents-driven + date-pruned bootstrap)
        refreshTrackedTranscripts(now: now)

        var discovered: [AgentSession] = []
        discovered.append(contentsOf: scanClaudeTranscripts(now: now))
        discovered.append(contentsOf: scanCodexTranscripts(now: now))
        discovered.append(contentsOf: scanAntigravityTranscripts(now: now))

        // 2. Merge live CLI processes (attach PID to matching transcript or create process-only session)
        for proc in processEntries {
            let cwd = proc.cwd
            let projectName = cwd.map { Self.lastPathComponent($0) } ?? proc.agent.displayName
            let normProcCWD = normalizePath(cwd)

            if let idx = discovered.firstIndex(where: {
                $0.agent == proc.agent &&
                $0.pid == nil &&
                normProcCWD != nil &&
                normalizePath($0.cwd) == normProcCWD
            }) {
                discovered[idx].pid = proc.pid
            } else {
                let id = "proc-\(proc.agent.rawValue)-\(proc.pid)"
                let session = AgentSession(
                    id: id,
                    agent: proc.agent,
                    status: .idle,
                    source: .scan,
                    cwd: cwd,
                    projectName: projectName,
                    summary: "CLI session (PID \(proc.pid))",
                    currentTool: nil,
                    toolDetail: nil,
                    modelName: nil,
                    pid: proc.pid,
                    startedAt: proc.startedAt,
                    updatedAt: proc.startedAt,
                    lastEvent: "process",
                    errorMessage: nil
                )
                discovered.append(session)
            }
        }

        // 3. Exclude persistent Master Harness sessions living under ~/.agent-pulse/ or tracked as Master session IDs
        let agentPulseRoot = normalizePath(homeDir.appendingPathComponent(".agent-pulse").path) ?? ""
        let masterSessionIDs = WorkstreamEngine.allPersistedMasterSessionIDs()
        discovered.removeAll { session in
            if masterSessionIDs.contains(session.id) {
                return true
            }
            if !agentPulseRoot.isEmpty, let normCWD = normalizePath(session.cwd) {
                if normCWD == agentPulseRoot || normCWD.hasPrefix(agentPulseRoot + "/") {
                    return true
                }
            }
            return false
        }

        return ScanResult(sessions: discovered, alivePIDs: alivePIDs)
    }

    // MARK: - Process scanning (libproc, zero fork/exec)

    private struct ProcessEntry {
        let pid: Int32
        let agent: AgentKind
        let startedAt: Date
        let cwd: String?
    }

    private func scanProcesses() -> ([ProcessEntry], Set<Int32>) {
        // 1. All alive PIDs (used by StateStore for dead-process protection)
        let estAll = proc_listallpids(nil, 0)
        var allBuf = [pid_t](repeating: 0, count: max(Int(estAll) + 128, 1024))
        let nAll = proc_listallpids(&allBuf, Int32(allBuf.count * MemoryLayout<pid_t>.size))

        var alivePIDs = Set<Int32>()
        if nAll > 0 {
            alivePIDs.reserveCapacity(Int(nAll))
            for i in 0..<Int(nAll) {
                let pid = allBuf[i]
                if pid > 0 {
                    alivePIDs.insert(pid)
                }
            }
        }

        // Prune exited PIDs from classification cache
        if !pidClassCache.isEmpty {
            pidClassCache = pidClassCache.filter { alivePIDs.contains($0.key) }
        }

        // 2. Inspect only current user's PIDs via libproc
        let uid = getuid()
        let bytesNeeded = proc_listpids(UInt32(PROC_UID_ONLY), uid, nil, 0)
        guard bytesNeeded > 0 else { return ([], alivePIDs) }
        let userCap = max(Int(bytesNeeded) / MemoryLayout<pid_t>.size + 64, 256)
        var userBuf = [pid_t](repeating: 0, count: userCap)
        let bytesRead = proc_listpids(
            UInt32(PROC_UID_ONLY),
            uid,
            &userBuf,
            Int32(userBuf.count * MemoryLayout<pid_t>.size)
        )
        let userCount = max(0, Int(bytesRead) / MemoryLayout<pid_t>.size)

        let selfPID = getpid()
        var pathBuf = [CChar](repeating: 0, count: 4096) // PROC_PIDPATHINFO_MAXSIZE
        var entries: [ProcessEntry] = []

        for i in 0..<userCount {
            let pid = userBuf[i]
            guard pid > 0, pid != selfPID else { continue }
            if LocalCLIBrain.isActiveBrainPID(pid) { continue }

            let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
            guard pathLen > 0 else { continue }

            // Fast zero-allocation C-byte pre-filter: skips ~98%+ of processes immediately
            guard Self.isCandidateExecPath(pathBuf, length: Int(pathLen)) else {
                continue
            }

            let execPath = String(cString: pathBuf)

            var bsdInfo = proc_bsdinfo()
            let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
            let hasBSD = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, bsdSize) == bsdSize
            let startSec = hasBSD ? bsdInfo.pbi_start_tvsec : 0
            let startUsec = hasBSD ? bsdInfo.pbi_start_tvusec : 0

            let agent: AgentKind?
            if let cached = pidClassCache[pid],
               cached.startSec == startSec,
               cached.startUsec == startUsec,
               cached.execPath == execPath {
                agent = cached.agent
            } else {
                let args = Self.readProcessArgs(pid: pid)
                let classified = Self.classifyCandidateProcess(execPath: execPath, args: args)
                pidClassCache[pid] = CachedPIDClassification(
                    startSec: startSec,
                    startUsec: startUsec,
                    execPath: execPath,
                    agent: classified
                )
                agent = classified
            }

            guard let agent else { continue }

            let cwd = Self.readProcessCWD(pid: pid)
            let startedAt: Date
            if startSec > 0 {
                startedAt = Date(timeIntervalSince1970: TimeInterval(startSec))
            } else {
                startedAt = Date()
            }

            entries.append(ProcessEntry(
                pid: pid,
                agent: agent,
                startedAt: startedAt,
                cwd: cwd
            ))
        }

        return (entries, alivePIDs)
    }

    /// Pure-byte ASCII pre-filter on `proc_pidpath` buffer. Returns true only for binaries
    /// that could possibly be Claude Code, Codex, Antigravity CLI, or a Node/Bun host.
    private static func isCandidateExecPath(_ buf: [CChar], length: Int) -> Bool {
        // Find last '/' in buf[0..<length]
        var lastSlash = -1
        for idx in 0..<length {
            if buf[idx] == 0x2F { // '/'
                lastSlash = idx
            }
        }
        let baseStart = lastSlash + 1
        let baseLen = length - baseStart

        // Quick basename match (case-insensitive ASCII): claude, codex, agy, node, bun
        if baseLen == 6 && asciiEqualsLower(buf, start: baseStart, len: 6, "claude") {
            return !asciiContainsExcludedApp(buf, length: length)
        }
        if baseLen == 5 && asciiEqualsLower(buf, start: baseStart, len: 5, "codex") {
            return !asciiContainsExcludedApp(buf, length: length)
        }
        if baseLen == 4 && asciiEqualsLower(buf, start: baseStart, len: 4, "node") {
            return !asciiContainsExcludedApp(buf, length: length)
        }
        if baseLen == 3 && (asciiEqualsLower(buf, start: baseStart, len: 3, "agy") ||
                            asciiEqualsLower(buf, start: baseStart, len: 3, "bun")) {
            return !asciiContainsExcludedApp(buf, length: length)
        }

        // Symlinked native Claude CLI resolves to ~/.local/share/claude/versions/<ver>
        if asciiContainsLower(buf, length: length, "/claude/versions/") ||
           asciiContainsLower(buf, length: length, "@anthropic-ai/claude-code") ||
           asciiContainsLower(buf, length: length, "/codex/bin/codex") ||
           asciiContainsLower(buf, length: length, "@openai/codex") ||
           asciiContainsLower(buf, length: length, "/.local/bin/agy") {
            return !asciiContainsExcludedApp(buf, length: length)
        }

        return false
    }

    private static func asciiContainsExcludedApp(_ buf: [CChar], length: Int) -> Bool {
        return asciiContainsLower(buf, length: length, "agentpulse") ||
               asciiContainsLower(buf, length: length, "agent-pulse") ||
               asciiContainsLower(buf, length: length, "claude.app") ||
               asciiContainsLower(buf, length: length, "codex.app")
    }

    @inline(__always)
    private static func asciiLowerByte(_ c: CChar) -> UInt8 {
        let u = UInt8(bitPattern: c)
        return (u >= 65 && u <= 90) ? (u &+ 32) : u
    }

    private static func asciiEqualsLower(_ buf: [CChar], start: Int, len: Int, _ needle: StaticString) -> Bool {
        guard len == needle.utf8CodeUnitCount else { return false }
        return needle.withUTF8Buffer { n in
            for i in 0..<len {
                if asciiLowerByte(buf[start + i]) != n[i] {
                    return false
                }
            }
            return true
        }
    }

    private static func asciiContainsLower(_ buf: [CChar], length: Int, _ needle: StaticString) -> Bool {
        let nLen = needle.utf8CodeUnitCount
        guard nLen > 0, length >= nLen else { return false }
        return needle.withUTF8Buffer { n in
            let first = n[0]
            let limit = length - nLen
            var i = 0
            while i <= limit {
                if asciiLowerByte(buf[i]) == first {
                    var j = 1
                    while j < nLen && asciiLowerByte(buf[i + j]) == n[j] {
                        j += 1
                    }
                    if j == nLen {
                        return true
                    }
                }
                i += 1
            }
            return false
        }
    }

    private static func classifyCandidateProcess(execPath: String, args: [String]?) -> AgentKind? {
        let execLower = execPath.lowercased()
        if execLower.contains("agentpulse") ||
           execLower.contains("agent-pulse") ||
           execLower.contains("claude.app") ||
           execLower.contains("codex.app") {
            return nil
        }

        let argv = args ?? []
        for arg in argv {
            let lower = arg.lowercased()
            if lower == "--disable-slash-commands" ||
               lower == "--no-session-persistence" ||
               lower.contains("agentpulse") ||
               lower.contains("agent-pulse") ||
               lower.contains("hook-report.py") {
                return nil
            }
        }

        let baseExec = lastPathComponent(execPath).lowercased()
        let firstArg = argv.first ?? execPath
        let firstLower = firstArg.lowercased()
        let baseFirst = lastPathComponent(firstArg).lowercased()
        let secondArg = argv.count > 1 ? argv[1] : ""
        let secondLower = secondArg.lowercased()
        let baseSecond = secondArg.isEmpty ? "" : lastPathComponent(secondArg).lowercased()

        // Exclude transient inspection commands if somehow matched
        if baseFirst == "ps" || baseFirst == "grep" || baseFirst == "rg" {
            return nil
        }

        // Claude Code CLI (native binary, symlinked versions/<ver>, or node/bun wrapper)
        let isNodeOrBun = (baseFirst == "node" || baseFirst == "bun" || baseExec == "node" || baseExec == "bun")
        if baseFirst == "claude" ||
           baseExec == "claude" ||
           execLower.contains("/claude/versions/") ||
           firstLower.contains("@anthropic-ai/claude-code") ||
           secondLower.contains("@anthropic-ai/claude-code") ||
           (isNodeOrBun && baseSecond == "claude") {
            if firstLower.contains("claude.app") || secondLower.contains("claude.app") {
                return nil
            }
            return .claude
        }

        // OpenAI Codex CLI
        if baseFirst == "codex" ||
           baseExec == "codex" ||
           execLower.contains("/codex/bin/codex") ||
           firstLower.contains("/codex/bin/codex") ||
           firstLower.contains("@openai/codex") ||
           secondLower.contains("/codex/bin/codex") ||
           secondLower.contains("@openai/codex") ||
           (isNodeOrBun && (baseSecond == "codex" || baseSecond == "codex.js")) {
            if firstLower.contains("codex.app") || secondLower.contains("codex.app") {
                return nil
            }
            return .codex
        }

        // Antigravity CLI (agy)
        if baseFirst == "agy" ||
           baseExec == "agy" ||
           execLower.contains("/.local/bin/agy") ||
           firstLower.contains("/.local/bin/agy") {
            return .agy
        }

        return nil
    }

    private static func readProcessArgs(pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: Int = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size,
              size <= 2_097_152 else {
            return nil
        }

        var buf = [UInt8](repeating: 0, count: size)
        var actualSize = size
        guard sysctl(&mib, 3, &buf, &actualSize, nil, 0) == 0,
              actualSize > MemoryLayout<Int32>.size else {
            return nil
        }

        let argc: Int32 = buf.withUnsafeBytes { $0.load(as: Int32.self) }
        guard argc > 0 else { return [] }

        var idx = MemoryLayout<Int32>.size
        // Skip exec_path C-string
        while idx < actualSize && buf[idx] != 0 { idx += 1 }
        // Skip NUL padding between exec_path and argv[0]
        while idx < actualSize && buf[idx] == 0 { idx += 1 }

        var args: [String] = []
        let maxArgs = min(Int(argc), 64)
        args.reserveCapacity(maxArgs)

        while idx < actualSize && args.count < maxArgs {
            let start = idx
            while idx < actualSize && buf[idx] != 0 { idx += 1 }
            if idx > start {
                // Cap individual huge JSON arguments so we don't allocate megabytes
                let sliceLen = min(idx - start, 512)
                args.append(String(decoding: buf[start..<(start + sliceLen)], as: UTF8.self))
            } else {
                args.append("")
            }
            idx += 1 // advance past NUL separator
        }
        return args
    }

    private static func readProcessCWD(pid: Int32) -> String? {
        var vnode = proc_vnodepathinfo()
        let expected = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let ret = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vnode, expected)
        guard ret == expected else { return nil }
        let path = withUnsafePointer(to: vnode.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                String(cString: $0)
            }
        }
        return path.isEmpty ? nil : path
    }

    // MARK: - FSEvents-driven + Date-pruned Transcript Discovery

    private func refreshTrackedTranscripts(now: Date) {
        let dirty = transcriptWatcher.drainDirtyPaths()
        if !dirty.claude.isEmpty { trackedClaudePaths.formUnion(dirty.claude) }
        if !dirty.codex.isEmpty { trackedCodexPaths.formUnion(dirty.codex) }
        if !dirty.agy.isEmpty { trackedAgyPaths.formUnion(dirty.agy) }

        let watcherHealthy = transcriptWatcher.isRunning
        let fullRescanInterval = watcherHealthy ? fallbackFullRescanInterval : fallbackNoWatcherInterval
        let needsFullRescan = !hasBootstrappedTranscripts
            || dirty.needsFullRescan
            || now.timeIntervalSince(lastFullRescanAt) >= fullRescanInterval

        if needsFullRescan {
            // Re-attach watcher if any previously absent root directory now exists
            transcriptWatcher.startIfNeeded()

            for (url, _, _) in recentJSONLFiles(in: claudeProjectsRoot, maxDepth: 2, within: lookbackSeconds, now: now, skipAgentPrefix: true) {
                trackedClaudePaths.insert(url.path)
            }
            for (url, _, _) in recentCodexJSONLFiles(in: codexSessionsRoot, within: lookbackSeconds, now: now, daysBack: 7) {
                trackedCodexPaths.insert(url.path)
            }
            for url in recentAntigravityTranscriptURLs(in: agyBrainRoot, within: lookbackSeconds, now: now) {
                trackedAgyPaths.insert(url.path)
            }

            hasBootstrappedTranscripts = true
            lastFullRescanAt = now
            lastCodexQuickSweepAt = now
        } else if now.timeIntervalSince(lastCodexQuickSweepAt) >= codexQuickSweepInterval {
            // Cheap 2-directory date-pruned check (today + yesterday) & watcher root check
            transcriptWatcher.startIfNeeded()
            for (url, _, _) in recentCodexJSONLFiles(in: codexSessionsRoot, within: lookbackSeconds, now: now, daysBack: 1) {
                trackedCodexPaths.insert(url.path)
            }
            lastCodexQuickSweepAt = now
        }

        // Prune stale cache entries not in any tracked set
        if !tailInfoCache.isEmpty {
            tailInfoCache = tailInfoCache.filter { path, _ in
                trackedClaudePaths.contains(path) ||
                trackedCodexPaths.contains(path) ||
                trackedAgyPaths.contains(path)
            }
        }
        if !codexHeadMetaCache.isEmpty {
            codexHeadMetaCache = codexHeadMetaCache.filter { trackedCodexPaths.contains($0.key) }
        }
    }

    private struct ActiveTranscriptFile {
        let url: URL
        let mtime: Date
        let ctime: Date
        let fileSize: UInt64
    }

    private func collectActiveTrackedFiles(
        paths: inout Set<String>,
        now: Date,
        limit: Int?
    ) -> [ActiveTranscriptFile] {
        guard !paths.isEmpty else { return [] }
        let fm = FileManager.default
        var active: [ActiveTranscriptFile] = []
        var stale: [String] = []

        for path in paths {
            guard let attrs = try? fm.attributesOfItem(atPath: path),
                  let mtime = attrs[.modificationDate] as? Date else {
                stale.append(path)
                continue
            }
            if now.timeIntervalSince(mtime) > lookbackSeconds {
                stale.append(path)
                continue
            }
            let ctime = (attrs[.creationDate] as? Date) ?? mtime
            let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            active.append(ActiveTranscriptFile(
                url: URL(fileURLWithPath: path, isDirectory: false),
                mtime: mtime,
                ctime: ctime,
                fileSize: fileSize
            ))
        }

        for path in stale {
            paths.remove(path)
        }

        active.sort { $0.mtime > $1.mtime }
        if let limit, active.count > limit {
            return Array(active.prefix(limit))
        }
        return active
    }

    // MARK: - Read-only Transcript Scanners

    private func scanAntigravityTranscripts(now: Date) -> [AgentSession] {
        let files = collectActiveTrackedFiles(paths: &trackedAgyPaths, now: now, limit: nil)
        var sessions: [AgentSession] = []

        for file in files {
            // ~/.gemini/antigravity/brain/<convID>/.system_generated/logs/transcript.jsonl
            let convDir = file.url
                .deletingLastPathComponent() // logs
                .deletingLastPathComponent() // .system_generated
                .deletingLastPathComponent() // <convID>
            let convID = convDir.lastPathComponent
            guard !convID.isEmpty else { continue }

            let age = now.timeIntervalSince(file.mtime)
            let tailInfo = cachedJSONLTail(url: file.url, mtime: file.mtime, fileSize: file.fileSize)
            let resolvedTitle = SessionMetadataResolver.shared
                .resolveAntigravityConversation(conversationID: convID)?
                .bestTitle

            let status: AgentStatus
            if age < 20 {
                status = tailInfo.toolName != nil ? .tool : .thinking
            } else if age < 180 {
                status = .done
            } else {
                status = .idle
            }

            let cwd = tailInfo.cwd
            let projectName = cwd.map { Self.lastPathComponent($0) } ?? "Antigravity"

            sessions.append(AgentSession(
                id: "agy-\(convID)",
                agent: .agy,
                status: status,
                source: .scan,
                cwd: cwd,
                projectName: projectName,
                summary: resolvedTitle ?? tailInfo.summary ?? "Conversation \(convID.prefix(8))",
                currentTool: status == .tool ? tailInfo.toolName : nil,
                toolDetail: status == .tool ? tailInfo.toolDetail : nil,
                modelName: tailInfo.model,
                pid: nil,
                startedAt: file.ctime,
                updatedAt: file.mtime,
                lastEvent: "transcript",
                errorMessage: nil,
                transcriptPath: file.url.path
            ))
        }

        return sessions
    }

    private func scanClaudeTranscripts(now: Date) -> [AgentSession] {
        let files = collectActiveTrackedFiles(paths: &trackedClaudePaths, now: now, limit: 8)
        var sessions: [AgentSession] = []

        for file in files {
            let name = file.url.deletingPathExtension().lastPathComponent
            if name.hasPrefix("agent-") { continue }

            let age = now.timeIntervalSince(file.mtime)
            let tailInfo = cachedJSONLTail(url: file.url, mtime: file.mtime, fileSize: file.fileSize)
            let desktopInfo = SessionMetadataResolver.shared.resolveClaudeDesktopSession(cliSessionID: name)

            let status: AgentStatus
            if age < 18 {
                status = tailInfo.toolName != nil ? .tool : .thinking
            } else if age < 180 {
                status = .done
            } else {
                status = .idle
            }

            let cwd = tailInfo.cwd ?? desktopInfo?.cwd
            let projectName = cwd.map { Self.lastPathComponent($0) }
                ?? file.url.deletingLastPathComponent().lastPathComponent
            let cleanSummary: String? = {
                if let t = desktopInfo?.title, !t.isEmpty { return t }
                if let s = tailInfo.summary, !s.hasPrefix("<system-reminder>") { return s }
                return nil
            }()

            sessions.append(AgentSession(
                id: "claude-\(name)",
                agent: .claude,
                status: status,
                source: .scan,
                cwd: cwd,
                projectName: projectName,
                summary: cleanSummary ?? "Claude session \(name.prefix(8))",
                currentTool: status == .tool ? tailInfo.toolName : nil,
                toolDetail: status == .tool ? tailInfo.toolDetail : nil,
                modelName: tailInfo.model,
                pid: nil,
                startedAt: file.ctime,
                updatedAt: file.mtime,
                lastEvent: "transcript",
                errorMessage: nil,
                transcriptPath: file.url.path
            ))
        }

        return sessions
    }

    private func scanCodexTranscripts(now: Date) -> [AgentSession] {
        let files = collectActiveTrackedFiles(paths: &trackedCodexPaths, now: now, limit: 8)
        var sessions: [AgentSession] = []

        for file in files {
            let name = file.url.deletingPathExtension().lastPathComponent
            let age = now.timeIntervalSince(file.mtime)
            let tailInfo = cachedJSONLTail(url: file.url, mtime: file.mtime, fileSize: file.fileSize)

            let prelimThreadID = SessionMetadataResolver.shared.extractCodexThreadID(
                sessionID: name,
                transcriptPath: nil
            )
            let threadInfo = prelimThreadID.flatMap {
                SessionMetadataResolver.shared.resolveCodexThread(threadID: $0)
            }

            // Skip archived threads, internal Codex subagents (e.g. Guardian review), and empty pre-warmed drafts.
            if let threadInfo {
                if threadInfo.isArchived || threadInfo.isSubagent {
                    continue
                }
                if !threadInfo.hasUserEvent
                    && tailInfo.summary == nil
                    && tailInfo.assistantSummary == nil
                    && tailInfo.toolName == nil {
                    continue
                }
            }

            let headMeta: SessionMetadataResolver.CodexHeadMeta?
            if tailInfo.cwd == nil && threadInfo?.cwd == nil {
                if let cached = codexHeadMetaCache[file.url.path] {
                    headMeta = cached
                } else if let loaded = SessionMetadataResolver.shared.readCodexHeadMeta(transcriptPath: file.url.path) {
                    codexHeadMetaCache[file.url.path] = loaded
                    headMeta = loaded
                } else {
                    headMeta = nil
                }
            } else {
                headMeta = nil
            }

            let threadID = prelimThreadID
                ?? headMeta?.threadID
                ?? SessionMetadataResolver.shared.extractCodexThreadID(sessionID: name, transcriptPath: file.url.path)
                ?? name
            let resolvedThread = threadInfo ?? SessionMetadataResolver.shared.resolveCodexThread(threadID: threadID)
            if let resolvedThread, resolvedThread.isArchived || resolvedThread.isSubagent {
                continue
            }

            let status: AgentStatus
            if tailInfo.isTurnComplete {
                status = age < 180 ? .done : .idle
            } else if age < 18 {
                status = tailInfo.toolName != nil ? .tool : .thinking
            } else if age < 180 {
                status = .done
            } else {
                status = .idle
            }

            let cwd = tailInfo.cwd ?? resolvedThread?.cwd ?? headMeta?.cwd
            let projectName = cwd.map { Self.lastPathComponent($0) } ?? "Codex"
            let summary = resolvedThread?.bestTitle
                ?? tailInfo.summary
                ?? tailInfo.assistantSummary
                ?? "Codex session"

            sessions.append(AgentSession(
                id: "codex-\(threadID)",
                agent: .codex,
                status: status,
                source: .scan,
                cwd: cwd,
                projectName: projectName,
                summary: summary,
                currentTool: status == .tool ? tailInfo.toolName : nil,
                toolDetail: status == .tool ? tailInfo.toolDetail : nil,
                modelName: tailInfo.model ?? resolvedThread?.model,
                pid: nil,
                startedAt: file.ctime,
                updatedAt: file.mtime,
                lastEvent: "transcript",
                errorMessage: nil,
                transcriptPath: file.url.path
            ))
        }

        return sessions
    }

    // MARK: - Bootstrap & Date-pruned Directory Discovery Helpers

    /// Date-pruned scan for `~/.codex/sessions/YYYY/MM/DD/*.jsonl`.
    /// Only visits the last `daysBack + 1` calendar days (in local & UTC calendars) instead of walking years of history.
    private func recentCodexJSONLFiles(
        in root: URL,
        within seconds: TimeInterval,
        now: Date,
        daysBack: Int
    ) -> [(URL, Date, Date)] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [] }

        var dayDirs: Set<URL> = []
        let calendars: [Calendar] = [Calendar.current, Calendar(identifier: .gregorian).withUTC()]

        for offset in 0...max(0, daysBack) {
            let date = now.addingTimeInterval(-TimeInterval(offset) * 86_400)
            for cal in calendars {
                let comps = cal.dateComponents([.year, .month, .day], from: date)
                guard let y = comps.year, let m = comps.month, let d = comps.day else { continue }
                let dir = root
                    .appendingPathComponent(String(format: "%04d", y), isDirectory: true)
                    .appendingPathComponent(String(format: "%02d", m), isDirectory: true)
                    .appendingPathComponent(String(format: "%02d", d), isDirectory: true)
                dayDirs.insert(dir)
            }
        }

        var results: [(URL, Date, Date)] = []
        for dayDir in dayDirs {
            guard let items = try? fm.contentsOfDirectory(
                at: dayDir,
                includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey, .creationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for item in items where item.pathExtension == "jsonl" {
                guard let vals = try? item.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey]),
                      let mtime = vals.contentModificationDate,
                      now.timeIntervalSince(mtime) <= seconds else {
                    continue
                }
                results.append((item, mtime, vals.creationDate ?? mtime))
            }
        }

        return results
            .sorted { $0.1 > $1.1 }
            .prefix(8)
            .map { $0 }
    }

    private func recentAntigravityTranscriptURLs(in brainDir: URL, within seconds: TimeInterval, now: Date) -> [URL] {
        let fm = FileManager.default
        guard let convDirs = try? fm.contentsOfDirectory(
            at: brainDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var results: [URL] = []
        for dir in convDirs {
            let transcript = dir
                .appendingPathComponent(".system_generated", isDirectory: true)
                .appendingPathComponent("logs", isDirectory: true)
                .appendingPathComponent("transcript.jsonl")

            guard let attrs = try? fm.attributesOfItem(atPath: transcript.path),
                  let mtime = attrs[.modificationDate] as? Date,
                  now.timeIntervalSince(mtime) <= seconds else {
                continue
            }
            results.append(transcript)
        }
        return results
    }

    private func recentJSONLFiles(
        in root: URL,
        maxDepth: Int,
        within seconds: TimeInterval,
        now: Date,
        skipAgentPrefix: Bool = false
    ) -> [(URL, Date, Date)] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [] }

        var results: [(URL, Date, Date)] = []

        func walk(_ dir: URL, depth: Int) {
            guard depth <= maxDepth else { return }
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey, .creationDateKey],
                options: [.skipsHiddenFiles]
            ) else { return }

            for item in items {
                guard let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey, .creationDateKey]) else {
                    continue
                }
                if vals.isDirectory == true {
                    walk(item, depth: depth + 1)
                } else if item.pathExtension == "jsonl", let mtime = vals.contentModificationDate {
                    if skipAgentPrefix && item.lastPathComponent.hasPrefix("agent-") {
                        continue
                    }
                    if now.timeIntervalSince(mtime) <= seconds {
                        results.append((item, mtime, vals.creationDate ?? mtime))
                    }
                }
            }
        }

        walk(root, depth: 1)
        return results
            .sorted { $0.1 > $1.1 }
            .prefix(8)
            .map { $0 }
    }

    // MARK: - Tail Inspection (cached by mtime + size)

    struct TailInfo: Equatable {
        var cwd: String?
        var summary: String?
        var assistantSummary: String?
        var toolName: String?
        var toolDetail: String?
        var model: String?
        var isTurnComplete: Bool = false
    }

    private func cachedJSONLTail(url: URL, mtime: Date, fileSize: UInt64) -> TailInfo {
        let mtimeSec = mtime.timeIntervalSince1970
        if let cached = tailInfoCache[url.path],
           cached.mtime == mtimeSec,
           cached.fileSize == fileSize {
            return cached.info
        }
        let info = inspectJSONLTail(url: url)
        tailInfoCache[url.path] = CachedTailInfo(mtime: mtimeSec, fileSize: fileSize, info: info)
        return info
    }

    private func inspectJSONLTail(url: URL) -> TailInfo {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return TailInfo() }
        defer { try? handle.close() }

        let fileSize = (try? handle.seekToEnd()) ?? 0
        let readBytes: UInt64 = min(fileSize, 65_536)
        let startOffset: UInt64 = fileSize > readBytes ? fileSize - readBytes : 0
        try? handle.seek(toOffset: startOffset)

        guard let data = try? handle.read(upToCount: Int(readBytes)), !data.isEmpty else {
            return TailInfo()
        }
        return Self.inspectJSONLTail(data: data, droppedFirstLine: startOffset > 0)
    }

    static func inspectJSONLTail(data: Data, droppedFirstLine: Bool = false) -> TailInfo {
        var info = TailInfo()
        var turnLifecycleDecided = false
        var sawAssistantReplyAfterTool = false
        var inspectedCount = 0

        var end = data.endIndex
        while end > data.startIndex && inspectedCount < 48 {
            let newline = data[..<end].lastIndex { $0 == 10 || $0 == 13 }
            if newline == nil && droppedFirstLine { break }
            let start = newline.map { $0 + 1 } ?? data.startIndex
            let line = data[start..<end]
            end = newline ?? data.startIndex
            guard !line.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                continue
            }
            inspectedCount += 1

            let rawType = (obj["type"] as? String ?? "").lowercased()
            let payload = obj["payload"] as? [String: Any]
            let pType = (payload?["type"] as? String ?? "").lowercased()
            let pRole = (payload?["role"] as? String ?? "").lowercased()

            // Track whether the newest turn lifecycle event in Codex JSONL already finished.
            if !turnLifecycleDecided {
                if rawType == "event_msg" && (pType == "task_complete" || pType == "turn_aborted") {
                    info.isTurnComplete = true
                    turnLifecycleDecided = true
                } else if rawType == "event_msg" && (pType == "task_started" || pType == "user_message") {
                    info.isTurnComplete = false
                    turnLifecycleDecided = true
                } else if rawType == "response_item" && (pType == "function_call" || pType == "custom_tool_call" || pType == "web_search_call") {
                    info.isTurnComplete = false
                    turnLifecycleDecided = true
                } else if rawType == "response_item" && pType == "message" && pRole == "user" {
                    if let blocks = payload?["content"] as? [[String: Any]],
                       blocks.contains(where: { SessionMetadataResolver.cleanCodexUserPrompt($0["text"] as? String) != nil }) {
                        info.isTurnComplete = false
                        turnLifecycleDecided = true
                    }
                }
            }

            if info.cwd == nil {
                if let cwd = obj["cwd"] as? String, !cwd.isEmpty {
                    info.cwd = cwd
                } else if let cwd = payload?["cwd"] as? String, !cwd.isEmpty {
                    info.cwd = cwd
                } else if let settings = payload?["thread_settings"] as? [String: Any],
                          let cwd = settings["cwd"] as? String, !cwd.isEmpty {
                    info.cwd = cwd
                }
            }

            if info.model == nil {
                if let m = obj["model"] as? String, !m.isEmpty {
                    info.model = m
                } else if let msg = obj["message"] as? [String: Any], let m = msg["model"] as? String, !m.isEmpty {
                    info.model = m
                } else if let m = payload?["model"] as? String, !m.isEmpty {
                    info.model = m
                } else if let settings = payload?["thread_settings"] as? [String: Any],
                          let m = settings["model"] as? String, !m.isEmpty {
                    info.model = m
                }
            }

            if info.toolName == nil && !info.isTurnComplete && !sawAssistantReplyAfterTool {
                if let tool = obj["tool_name"] as? String ?? obj["name"] as? String {
                    info.toolName = tool
                } else if let msg = obj["message"] as? [String: Any],
                          let content = msg["content"] as? [[String: Any]] {
                    for block in content.reversed() {
                        if (block["type"] as? String) == "tool_use", let name = block["name"] as? String {
                            info.toolName = name
                            break
                        }
                    }
                } else if rawType == "response_item", let payload {
                    if pType == "function_call", let name = payload["name"] as? String, !name.isEmpty {
                        info.toolName = name
                        info.toolDetail = Self.extractCodexToolDetail(argumentsJSON: payload["arguments"] as? String)
                    } else if pType == "custom_tool_call", let name = payload["name"] as? String, !name.isEmpty {
                        info.toolName = name
                        info.toolDetail = Self.extractCodexCustomToolDetail(input: payload["input"] as? String)
                    } else if pType == "web_search_call" {
                        info.toolName = "web_search"
                        if let action = payload["action"] as? [String: Any],
                           let q = action["query"] as? String, !q.isEmpty {
                            info.toolDetail = Self.truncateStatic(q, limit: 72)
                        }
                    }
                } else if rawType == "event_msg", pType == "item_completed",
                          let item = payload?["item"] as? [String: Any] {
                    let itemType = (item["type"] as? String ?? "").lowercased()
                    if itemType == "commandexecution" {
                        info.toolName = "exec_command"
                        info.toolDetail = Self.extractCodexCommandDetail(item["command"])
                    } else if itemType == "mcptoolcall" {
                        let tool = (item["tool"] as? String) ?? (item["server"] as? String)
                        if let tool, !tool.isEmpty {
                            info.toolName = tool
                            info.toolDetail = item["server"] as? String
                        }
                    } else if itemType == "filechange" {
                        info.toolName = "file_change"
                    }
                }
            }

            // Codex assistant outputs (also mark that no older tool call is still active).
            if rawType == "event_msg", let payload {
                if pType == "task_complete", let msg = payload["last_agent_message"] as? String {
                    if info.assistantSummary == nil, let cleaned = TranscriptTailReader.cleanCompactActivity(msg, limit: 80) {
                        info.assistantSummary = cleaned
                    }
                    sawAssistantReplyAfterTool = true
                } else if pType == "agent_message", let msg = payload["message"] as? String {
                    if info.assistantSummary == nil, let cleaned = TranscriptTailReader.cleanCompactActivity(msg, limit: 80) {
                        info.assistantSummary = cleaned
                    }
                    sawAssistantReplyAfterTool = true
                } else if pType == "item_completed",
                          let item = payload["item"] as? [String: Any],
                          (item["type"] as? String ?? "").lowercased() == "agentmessage",
                          let content = item["content"] as? [[String: Any]] {
                    if info.assistantSummary == nil,
                       let text = content.reversed().compactMap({ $0["text"] as? String }).first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
                       let cleaned = TranscriptTailReader.cleanCompactActivity(text, limit: 80) {
                        info.assistantSummary = cleaned
                    }
                    sawAssistantReplyAfterTool = true
                }
            } else if rawType == "response_item", pType == "message", pRole == "assistant",
                      let content = payload?["content"] as? [[String: Any]] {
                if info.assistantSummary == nil,
                   let text = content.reversed().compactMap({ item -> String? in
                       let t = (item["type"] as? String ?? "").lowercased()
                       guard t == "output_text" || t == "text" else { return nil }
                       return item["text"] as? String
                   }).first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
                   let cleaned = TranscriptTailReader.cleanCompactActivity(text, limit: 80) {
                    info.assistantSummary = cleaned
                }
                sawAssistantReplyAfterTool = true
            }

            if info.summary == nil {
                if let prompt = obj["lastUserInput"] as? String, !prompt.isEmpty {
                    info.summary = Self.truncateStatic(prompt, limit: 72)
                } else if rawType == "user",
                          let msg = obj["message"] as? [String: Any] {
                    if let content = msg["content"] as? String, !content.isEmpty {
                        info.summary = Self.truncateStatic(content, limit: 72)
                    } else if let blocks = msg["content"] as? [[String: Any]],
                              let firstText = blocks.first(where: { ($0["type"] as? String) == "text" })?["text"] as? String {
                        info.summary = Self.truncateStatic(firstText, limit: 72)
                    }
                } else if rawType == "event_msg", pType == "user_message",
                          let msg = payload?["message"] as? String,
                          let cleaned = SessionMetadataResolver.cleanCodexUserPrompt(msg, limit: 72) {
                    info.summary = cleaned
                } else if rawType == "event_msg", pType == "item_completed",
                          let item = payload?["item"] as? [String: Any],
                          (item["type"] as? String ?? "").lowercased() == "usermessage",
                          let blocks = item["content"] as? [[String: Any]],
                          let rawText = blocks.compactMap({ $0["text"] as? String }).first(where: { SessionMetadataResolver.cleanCodexUserPrompt($0) != nil }),
                          let cleaned = SessionMetadataResolver.cleanCodexUserPrompt(rawText, limit: 72) {
                    info.summary = cleaned
                } else if rawType == "response_item", pType == "message", pRole == "user",
                          let blocks = payload?["content"] as? [[String: Any]],
                          let rawText = blocks.compactMap({ $0["text"] as? String }).first(where: { SessionMetadataResolver.cleanCodexUserPrompt($0) != nil }),
                          let cleaned = SessionMetadataResolver.cleanCodexUserPrompt(rawText, limit: 72) {
                    info.summary = cleaned
                }
            }
        }

        return info
    }

    private static func extractCodexToolDetail(argumentsJSON: String?) -> String? {
        guard let argumentsJSON, !argumentsJSON.isEmpty,
              let data = argumentsJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        for key in ["cmd", "command", "file_path", "path", "pattern", "query", "url", "description"] {
            if let val = obj[key] as? String, !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return truncateStatic(val, limit: 72)
            }
        }
        return nil
    }

    private static func extractCodexCustomToolDetail(input: String?) -> String? {
        guard let input, !input.isEmpty else { return nil }
        for rawLine in input.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line == "*** Begin Patch" { continue }
            return truncateStatic(line, limit: 72)
        }
        return nil
    }

    private static func extractCodexCommandDetail(_ raw: Any?) -> String? {
        if let arr = raw as? [String], !arr.isEmpty {
            // Strip `/bin/zsh -lc` / `/bin/bash -lc` shell wrapper prefix for readable display.
            if arr.count >= 3,
               (arr[0].hasSuffix("/zsh") || arr[0].hasSuffix("/bash") || arr[0].hasSuffix("/sh")),
               arr[1].hasPrefix("-") {
                return truncateStatic(arr[2...].joined(separator: " "), limit: 72)
            }
            return truncateStatic(arr.joined(separator: " "), limit: 72)
        }
        if let str = raw as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return truncateStatic(str, limit: 72)
        }
        return nil
    }

    private static func truncateStatic(_ text: String, limit: Int) -> String {
        let singleLine = text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if singleLine.count <= limit { return singleLine }
        return String(singleLine.prefix(limit - 1)) + "…"
    }

    private func truncate(_ text: String, limit: Int) -> String {
        Self.truncateStatic(text, limit: limit)
    }

    private func normalizePath(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: false).standardized.path
    }

    private static func lastPathComponent(_ path: String) -> String {
        var end = path.endIndex
        while end > path.startIndex {
            let prev = path.index(before: end)
            if path[prev] == "/" {
                end = prev
            } else {
                break
            }
        }
        guard end > path.startIndex else { return "/" }
        let trimmed = path[..<end]
        if let slash = trimmed.lastIndex(of: "/") {
            return String(trimmed[trimmed.index(after: slash)...])
        }
        return String(trimmed)
    }
}

private extension Calendar {
    func withUTC() -> Calendar {
        var copy = self
        copy.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return copy
    }
}

// MARK: - FSEvents Transcript Watcher

private final class TranscriptWatcher: @unchecked Sendable {
    struct DirtyBatch {
        var claude: Set<String> = []
        var codex: Set<String> = []
        var agy: Set<String> = []
        var needsFullRescan: Bool = false
    }

    private let claudeRoot: String
    private let codexRoot: String
    private let agyRoot: String
    private let claudePrefix: String
    private let codexPrefix: String
    private let agyPrefix: String

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.agentpulse.fsevents", qos: .utility)
    private var stream: FSEventStreamRef?
    private var watchedRoots: Set<String> = []
    private var pending = DirtyBatch()

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stream != nil
    }

    init(claudeRoot: String, codexRoot: String, agyRoot: String) {
        self.claudeRoot = claudeRoot
        self.codexRoot = codexRoot
        self.agyRoot = agyRoot
        self.claudePrefix = claudeRoot.hasSuffix("/") ? claudeRoot : claudeRoot + "/"
        self.codexPrefix = codexRoot.hasSuffix("/") ? codexRoot : codexRoot + "/"
        self.agyPrefix = agyRoot.hasSuffix("/") ? agyRoot : agyRoot + "/"
    }

    deinit {
        stop()
    }

    func startIfNeeded() {
        let fm = FileManager.default
        let existingRoots = Set([claudeRoot, codexRoot, agyRoot].filter { fm.fileExists(atPath: $0) })
        guard !existingRoots.isEmpty else { return }

        lock.lock()
        if stream != nil && watchedRoots == existingRoots {
            lock.unlock()
            return
        }
        lock.unlock()

        stop()

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let pathsToWatch = Array(existingRoots) as CFArray
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagIgnoreSelf
        )

        guard let newStream = FSEventStreamCreate(
            kCFAllocatorDefault,
            transcriptFSEventCallback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.4,
            flags
        ) else {
            return
        }

        FSEventStreamSetDispatchQueue(newStream, queue)
        if FSEventStreamStart(newStream) {
            lock.lock()
            stream = newStream
            watchedRoots = existingRoots
            lock.unlock()
        } else {
            FSEventStreamInvalidate(newStream)
            FSEventStreamRelease(newStream)
        }
    }

    func stop() {
        lock.lock()
        let oldStream = stream
        stream = nil
        watchedRoots.removeAll()
        lock.unlock()

        if let oldStream {
            FSEventStreamStop(oldStream)
            FSEventStreamInvalidate(oldStream)
            FSEventStreamRelease(oldStream)
        }
    }

    func drainDirtyPaths() -> DirtyBatch {
        lock.lock()
        let batch = pending
        pending = DirtyBatch()
        lock.unlock()
        return batch
    }

    fileprivate func handleEvents(
        count: Int,
        rawPaths: UnsafePointer<UnsafePointer<CChar>>,
        flags: UnsafePointer<FSEventStreamEventFlags>
    ) {
        var claudeHits: [String] = []
        var codexHits: [String] = []
        var agyHits: [String] = []
        var rescan = false

        let rescanMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs |
            kFSEventStreamEventFlagEventIdsWrapped |
            kFSEventStreamEventFlagHistoryDone
        )

        for i in 0..<count {
            let f = flags[i]
            if (f & rescanMask) != 0 && (f & FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)) == 0 {
                rescan = true
            }

            let path = String(cString: rawPaths[i])
            guard path.hasSuffix(".jsonl") else { continue }

            if path.hasPrefix(claudePrefix) {
                let name = path.split(separator: "/").last ?? ""
                if !name.hasPrefix("agent-") {
                    claudeHits.append(path)
                }
            } else if path.hasPrefix(codexPrefix) {
                codexHits.append(path)
            } else if path.hasPrefix(agyPrefix), path.hasSuffix("/.system_generated/logs/transcript.jsonl") {
                agyHits.append(path)
            }
        }

        guard rescan || !claudeHits.isEmpty || !codexHits.isEmpty || !agyHits.isEmpty else {
            return
        }

        lock.lock()
        if rescan { pending.needsFullRescan = true }
        for p in claudeHits { pending.claude.insert(p) }
        for p in codexHits { pending.codex.insert(p) }
        for p in agyHits { pending.agy.insert(p) }
        lock.unlock()
    }
}

private func transcriptFSEventCallback(
    _ streamRef: ConstFSEventStreamRef,
    _ clientCallBackInfo: UnsafeMutableRawPointer?,
    _ numEvents: Int,
    _ eventPaths: UnsafeMutableRawPointer,
    _ eventFlags: UnsafePointer<FSEventStreamEventFlags>,
    _ eventIds: UnsafePointer<FSEventStreamEventId>
) {
    guard let info = clientCallBackInfo, numEvents > 0 else { return }
    let watcher = Unmanaged<TranscriptWatcher>.fromOpaque(info).takeUnretainedValue()
    let paths = eventPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
    watcher.handleEvents(count: numEvents, rawPaths: paths, flags: eventFlags)
}
