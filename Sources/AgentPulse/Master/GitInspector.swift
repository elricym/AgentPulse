import Foundation

/// Lightweight, TTL-cached Git ground-truth inspector (branch, dirty count, repo root).
final class GitInspector: @unchecked Sendable {
    private struct CacheEntry {
        let snapshot: GitSnapshot?
        let fetchedAt: Date
    }

    private let lock = NSLock()
    private var cache: [String: CacheEntry] = [:]
    private let ttl: TimeInterval = 15.0

    func inspect(path: String?) -> GitSnapshot? {
        guard let path, !path.isEmpty else { return nil }
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path

        lock.lock()
        if let entry = cache[normalized], Date().timeIntervalSince(entry.fetchedAt) < ttl {
            lock.unlock()
            return entry.snapshot
        }
        lock.unlock()

        let snapshot = fetchGitSnapshot(at: normalized)

        lock.lock()
        cache[normalized] = CacheEntry(snapshot: snapshot, fetchedAt: Date())
        lock.unlock()

        return snapshot
    }

    func invalidateCache() {
        lock.lock()
        cache.removeAll()
        lock.unlock()
    }

    private func fetchGitSnapshot(at path: String) -> GitSnapshot? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }

        guard let topLevel = runGit(["rev-parse", "--show-toplevel"], cwd: path)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !topLevel.isEmpty else {
            return nil
        }

        var branch = runGit(["branch", "--show-current"], cwd: topLevel)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if branch.isEmpty {
            branch = runGit(["rev-parse", "--short", "HEAD"], cwd: topLevel)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "detached"
        }

        let statusOut = runGit(["status", "--porcelain"], cwd: topLevel) ?? ""
        var staged = 0
        var unstaged = 0
        var untracked = 0

        for line in statusOut.split(separator: "\n", omittingEmptySubsequences: true) {
            if line.hasPrefix("??") {
                untracked += 1
            } else {
                let chars = Array(line)
                if chars.count >= 2 {
                    if chars[0] != " " && chars[0] != "?" { staged += 1 }
                    if chars[1] != " " && chars[1] != "?" { unstaged += 1 }
                }
            }
        }
        let dirtyTotal = statusOut.split(separator: "\n", omittingEmptySubsequences: true).count

        let lastCommit = runGit(["log", "-1", "--pretty=%s"], cwd: topLevel)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let repoName = mainRepoName(topLevel: topLevel)

        return GitSnapshot(
            repoRoot: topLevel,
            repoName: repoName,
            branch: branch,
            dirtyFileCount: dirtyTotal,
            stagedCount: staged,
            unstagedCount: unstaged,
            untrackedCount: untracked,
            lastCommitSubject: lastCommit?.isEmpty == true ? nil : lastCommit,
            inspectedAt: Date()
        )
    }

    /// Project name for any path: the main repository's folder name, even when `path` is inside a
    /// linked worktree. Falls back to path-based naming outside git.
    func repoName(forPath path: String) -> String {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue,
              let topLevel = runGit(["rev-parse", "--show-toplevel"], cwd: path)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !topLevel.isEmpty else {
            return ProjectNaming.name(forPath: path)
        }
        return mainRepoName(topLevel: topLevel)
    }

    /// Linked worktrees share the main repo's git dir (`<main>/.git`), so its parent names the repo.
    private func mainRepoName(topLevel: String) -> String {
        if let common = runGit(["rev-parse", "--path-format=absolute", "--git-common-dir"], cwd: topLevel)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !common.isEmpty {
            let url = URL(fileURLWithPath: common).standardizedFileURL
            let name = url.lastPathComponent == ".git"
                ? url.deletingLastPathComponent().lastPathComponent
                : url.deletingPathExtension().lastPathComponent // bare repo: `repo.git`
            if !name.isEmpty { return name }
        }
        return ProjectNaming.name(forPath: topLevel)
    }

    private func runGit(_ args: [String], cwd: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", cwd] + args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }
}
