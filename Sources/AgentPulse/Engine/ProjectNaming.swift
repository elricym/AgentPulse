import Foundation

/// Turns paths and folder names into the repo-level project name the user thinks in,
/// dropping worktree folder names (`feature-preview`, `example-backend-x-handle`, …).
enum ProjectNaming {
    private static let worktreeMarkers = ["/.claude/worktrees/", "/.codex/worktrees/", "/.worktrees/"]

    /// macOS per-user temp dirs (`$TMPDIR`). Sessions there are tool probes, not the user's work
    /// (e.g. Antigravity's `vibe-antigravity-probes/<UUID>`), so they never reach the board.
    private static let systemTempPrefixes = ["/var/folders/", "/private/var/folders/"]

    static func isSystemTempPath(_ path: String?) -> Bool {
        guard let path, !path.isEmpty else { return false }
        return systemTempPrefixes.contains { path.hasPrefix($0) }
    }

    /// `/x/repo/.claude/worktrees/foo` → `repo`. Uses the innermost worktree marker, so
    /// `/m/.claude/worktrees/a/code/sdk/.worktrees/sdk-x` → `sdk`. A path that goes deeper than the
    /// worktree folder (`…/worktrees/foo/code/example-backend`) names its own last folder, as any path does.
    /// Git worktrees that live elsewhere are resolved by `GitInspector` via the common git dir.
    static func name(forPath path: String) -> String {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        let innermost = worktreeMarkers
            .compactMap { trimmed.range(of: $0, options: .backwards) }
            .max { $0.lowerBound < $1.lowerBound }
        if let range = innermost {
            let afterMarker = trimmed[range.upperBound...]
            let isWorktreeRoot = !afterMarker.isEmpty && !afterMarker.contains("/")
            if isWorktreeRoot {
                let owner = URL(fileURLWithPath: String(trimmed[..<range.lowerBound])).lastPathComponent
                if !owner.isEmpty { return owner }
            }
        }
        return URL(fileURLWithPath: trimmed).lastPathComponent
    }

    /// The repository a worktree belongs to, wherever the worktree is. Git writes it into the worktree's `.git` file.
    static func repository(at path: String) -> String? {
        guard let text = try? String(contentsOfFile: path + "/.git", encoding: .utf8), text.hasPrefix("gitdir: "),
              let end = text.range(of: "/.git/worktrees/") else { return nil }
        return URL(fileURLWithPath: String(text[text.index(text.startIndex, offsetBy: 8)..<end.lowerBound])).lastPathComponent
    }

    /// Cleans a name that may be a Claude projects folder (`-Users-demo-x-sample-repo--claude-worktrees-foo`)
    /// or a path; anything else is returned as-is.
    static func displayName(_ raw: String) -> String {
        if raw.hasPrefix("/") { return name(forPath: raw) }
        guard raw.hasPrefix("-") else { return raw }
        return name(forClaudeProjectDir: raw)
    }

    /// Claude encodes a cwd by replacing every non-alphanumeric character with `-`. Strip any
    /// worktree suffix, then walk the filesystem to recover where the real folder boundaries are.
    static func name(forClaudeProjectDir dir: String) -> String {
        var encoded = dir
        for marker in ["--claude-worktrees-", "--codex-worktrees-", "--worktrees-"] {
            if let range = encoded.range(of: marker) {
                encoded = String(encoded[..<range.lowerBound])
                break
            }
        }
        let tokens = encoded.split(separator: "-", omittingEmptySubsequences: true).map(String.init)
        guard !tokens.isEmpty else { return dir }
        if let path = resolve(tokens: tokens, from: 0, current: "", budget: 2000).path {
            return URL(fileURLWithPath: path).lastPathComponent
        }
        return tokens.last ?? dir
    }

    /// Depth-first search over where the `-`s were really `/`s, pruned by what exists on disk.
    private static func resolve(tokens: [String], from index: Int, current: String, budget: Int) -> (path: String?, budget: Int) {
        if index == tokens.count {
            return (current.isEmpty ? nil : current, budget)
        }
        var remaining = budget
        for end in index..<tokens.count {
            remaining -= 1
            if remaining <= 0 { return (nil, 0) }
            let component = tokens[index...end].joined(separator: "-")
            let candidate = current + "/" + component
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            let result = resolve(tokens: tokens, from: end + 1, current: candidate, budget: remaining)
            if let path = result.path { return (path, result.budget) }
            remaining = result.budget
        }
        return (nil, remaining)
    }
}
