import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

@MainActor
final class SessionFocuser {
    struct FocusResult {
        let success: Bool
        let message: String
    }

    struct FocusTarget {
        let sessionID: String?
        let agent: AgentKind
        let projectName: String
        let cwd: String?
        let transcriptPath: String?
        let titleHints: [String]
        let pid: Int32?
        let tty: String?
        let hostAppHint: String?
        let tmuxPane: String?
    }

    static var hasAccessibilityPermission: Bool {
        AXIsProcessTrusted()
    }

    static func requestAccessibilityPermission() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    // Known coding/terminal host apps (Bundle IDs)
    private static let knownHostBundleIDs: [String] = [
        "com.google.antigravity",
        "com.google.antigravity.ide",
        "com.anthropic.claudefordesktop",
        "com.openai.codex",
        "sh.paseo.desktop",               // Paseo
        "com.todesktop.230313mzl4w4u92", // Cursor / ToDesktop
        "com.t3tools.t3code",             // T3 Code
        "com.microsoft.VSCode",
        "com.mitchellh.ghostty",
        "dev.warp.Warp-Stable",
        "com.googlecode.iterm2",
        "com.apple.Terminal",
        "com.github.wez.wezterm",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "dev.zed.Zed"
    ]

    private static let terminalOrIDEBundleIDs: Set<String> = [
        "com.mitchellh.ghostty",
        "dev.warp.Warp-Stable",
        "com.googlecode.iterm2",
        "com.apple.Terminal",
        "com.github.wez.wezterm",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "com.todesktop.230313mzl4w4u92",
        "com.t3tools.t3code",
        "com.microsoft.VSCode",
        "dev.zed.Zed"
    ]

    private static let desktopAgentBundleIDs: Set<String> = [
        "com.anthropic.claudefordesktop",
        "com.openai.codex",
        "com.google.antigravity",
        "com.google.antigravity.ide",
        "sh.paseo.desktop"
    ]

    // Track in-flight async Antigravity navigation so rapid re-clicks cancel stale tasks
    private var pendingNavigationTask: Task<Void, Never>?

    // MARK: - Public API

    func awaitPendingNavigation() async {
        if let task = pendingNavigationTask {
            await task.value
        }
    }

    func resolveTmuxPane(for target: FocusTarget) -> String? {
        if let pane = target.tmuxPane, !pane.isEmpty {
            return pane
        }
        guard let pid = target.pid, pid > 0, isInsideTmux(pid: pid) else { return nil }
        guard let tty = target.tty ?? resolveTTY(for: pid) else { return nil }
        return lookupTmuxPane(forTTY: tty)
    }

    func resolveTargetApplication(for target: FocusTarget) -> NSRunningApplication? {
        var resolvedTTY: String? = target.tty
        var ancestorApp: NSRunningApplication? = nil
        if let pid = target.pid, pid > 0 {
            if resolvedTTY == nil {
                resolvedTTY = resolveTTY(for: pid)
            }
            ancestorApp = findHostApplication(for: pid)
        }
        let ancestorBID = ancestorApp?.bundleIdentifier ?? ""
        let inferredHint: String? = {
            if let h = target.hostAppHint, !h.isEmpty { return h }
            if let cwd = target.cwd, cwd.contains("/.paseo/") { return "Paseo" }
            return nil
        }()
        let hintApp = inferredHint.flatMap { resolveApp(fromHostHint: $0) }
        let hintBID = hintApp?.bundleIdentifier ?? ""

        let isTerminalOrIDE =
            (target.tmuxPane != nil && !(target.tmuxPane ?? "").isEmpty)
            || (resolvedTTY != nil && !Self.desktopAgentBundleIDs.contains(ancestorBID))
            || Self.terminalOrIDEBundleIDs.contains(ancestorBID)
            || (ancestorApp == nil && Self.terminalOrIDEBundleIDs.contains(hintBID))

        if isTerminalOrIDE {
            return ancestorApp ?? hintApp
        }

        if let ancestorApp, Self.desktopAgentBundleIDs.contains(ancestorBID) {
            return ancestorApp
        }
        if let hintApp, Self.desktopAgentBundleIDs.contains(hintBID) {
            return hintApp
        }
        if let nativeApp = findNativeApp(for: target.agent) {
            return nativeApp
        }
        return ancestorApp ?? hintApp
    }

    func makeTarget(session: AgentSession, fallbackPID: Int32? = nil, extraHints: [String] = []) -> FocusTarget {
        let hints = buildTitleHints(
            primary: [session.summary, session.projectName] + extraHints,
            cwd: session.cwd
        )
        return FocusTarget(
            sessionID: session.id,
            agent: session.agent,
            projectName: session.projectName,
            cwd: session.cwd,
            transcriptPath: session.transcriptPath,
            titleHints: hints,
            pid: session.pid ?? fallbackPID,
            tty: session.tty,
            hostAppHint: session.hostApp,
            tmuxPane: session.tmuxPane
        )
    }

    func focus(session: AgentSession, fallbackPID: Int32? = nil, extraHints: [String] = []) -> FocusResult {
        return focus(target: makeTarget(session: session, fallbackPID: fallbackPID, extraHints: extraHints))
    }

    func focus(workstream: Workstream, liveSessions: [AgentSession], fallbackPID: Int32? = nil) -> FocusResult {
        let extraHints = [workstream.title, workstream.branch].compactMap { $0 }
        if let primary = liveSessions.first(where: { $0.status == .waiting || $0.status == .error })
            ?? liveSessions.first(where: { $0.status.isActive })
            ?? liveSessions.first {
            return focus(session: primary, fallbackPID: fallbackPID, extraHints: extraHints)
        }

        let primaryAgent = workstream.agents.first ?? .agy
        let hints = buildTitleHints(
            primary: [workstream.title, workstream.projectName, workstream.branch],
            cwd: workstream.repoPath
        )
        let target = FocusTarget(
            sessionID: workstream.sessionIDs.last,
            agent: primaryAgent,
            projectName: workstream.projectName,
            cwd: workstream.repoPath,
            transcriptPath: nil,
            titleHints: hints,
            pid: fallbackPID,
            tty: nil,
            hostAppHint: nil,
            tmuxPane: nil
        )
        return focus(target: target)
    }

    func focus(target: FocusTarget) -> FocusResult {
        pendingNavigationTask?.cancel()
        pendingNavigationTask = nil

        let axTrusted = Self.hasAccessibilityPermission

        // Inspect live process ancestry & TTY to distinguish Terminal CLI sessions from Desktop GUI app sessions
        var resolvedTTY: String? = target.tty
        var ancestorApp: NSRunningApplication? = nil
        if let pid = target.pid, pid > 0 {
            if resolvedTTY == nil {
                resolvedTTY = resolveTTY(for: pid)
            }
            ancestorApp = findHostApplication(for: pid)
        }

        let ancestorBID = ancestorApp?.bundleIdentifier ?? ""
        let inferredHint: String? = {
            if let h = target.hostAppHint, !h.isEmpty { return h }
            if let cwd = target.cwd, cwd.contains("/.paseo/") { return "Paseo" }
            return nil
        }()
        let hintApp = inferredHint.flatMap { resolveApp(fromHostHint: $0) }
        let hintBID = hintApp?.bundleIdentifier ?? ""

        let isTerminalOrIDESession =
            (target.tmuxPane != nil && !(target.tmuxPane ?? "").isEmpty)
            || (resolvedTTY != nil && !Self.desktopAgentBundleIDs.contains(ancestorBID))
            || Self.terminalOrIDEBundleIDs.contains(ancestorBID)
            || (ancestorApp == nil && Self.terminalOrIDEBundleIDs.contains(hintBID))

        // 1. Terminal / IDE-hosted CLI session -> switch tmux pane / exact TTY tab / exact window
        if isTerminalOrIDESession {
            if let pane = target.tmuxPane, !pane.isEmpty {
                switchTmuxPane(targetPane: pane)
            } else if let pid = target.pid, let tty = resolvedTTY, isInsideTmux(pid: pid) {
                switchTmuxPane(forTTY: tty)
            }

            if let app = ancestorApp ?? hintApp {
                return activateSpecificWindow(app: app, target: target, tty: resolvedTTY, axTrusted: axTrusted)
            }
        }

        // 2. Desktop Agent App direct session-page navigation (Claude / Codex / Antigravity)
        if let directResult = tryDirectDesktopSessionNavigation(
            target: target,
            ancestorApp: ancestorApp,
            hintApp: hintApp,
            axTrusted: axTrusted
        ) {
            return directResult
        }

        // 3. Fallback: ancestor app or hook-captured hostAppHint
        if let app = ancestorApp ?? hintApp {
            if let pane = target.tmuxPane, !pane.isEmpty {
                switchTmuxPane(targetPane: pane)
            }
            return activateSpecificWindow(app: app, target: target, tty: resolvedTTY, axTrusted: axTrusted)
        }

        // 4. Cross-app exact window / tab title scoring
        if let match = findBestWindowMatchAcrossApps(target: target, axTrusted: axTrusted) {
            let appName = match.app.localizedName ?? "App"
            yieldAndActivate(match.app)

            if let axWin = match.axWindow {
                raiseAXWindow(axWin, tabElement: match.axTab)
                let label = match.matchedTitle.isEmpty ? target.projectName : String(match.matchedTitle.prefix(34))
                return FocusResult(success: true, message: T("已定位 \(appName) · \(label)", "Opened \(appName) · \(label)"))
            }

            let suffix = axTrusted ? "" : T("（开启辅助功能可精确切窗）", " (allow Accessibility to pick the exact window)")
            return FocusResult(success: true, message: T("已切换至 \(appName) · \(target.projectName)\(suffix)", "Switched to \(appName) · \(target.projectName)\(suffix)"))
        }

        // 5. Agent-native desktop app (exact Bundle ID match, NEVER Finder)
        if let nativeApp = findNativeApp(for: target.agent) {
            return activateSpecificWindow(app: nativeApp, target: target, tty: resolvedTTY, axTrusted: axTrusted)
        }

        // 6. Any running coding/terminal host app
        if let fallbackApp = findFirstRunningHostApp() {
            return activateSpecificWindow(app: fallbackApp, target: target, tty: resolvedTTY, axTrusted: axTrusted)
        }

        return FocusResult(success: false, message: T("未找到 \(target.projectName) 对应的运行中应用窗口", "No open window found for \(target.projectName)"))
    }

    // MARK: - Direct Session-Page Navigation (Claude / Codex / Antigravity)

    private func tryDirectDesktopSessionNavigation(
        target: FocusTarget,
        ancestorApp: NSRunningApplication?,
        hintApp: NSRunningApplication?,
        axTrusted: Bool
    ) -> FocusResult? {
        switch target.agent {
        case .claude:
            return tryFocusClaudeDesktopSession(
                target: target,
                ancestorApp: ancestorApp,
                hintApp: hintApp
            )
        case .codex:
            return tryFocusCodexDesktopSession(
                target: target,
                ancestorApp: ancestorApp,
                hintApp: hintApp
            )
        case .agy:
            return tryFocusAntigravityDesktopSession(
                target: target,
                ancestorApp: ancestorApp,
                hintApp: hintApp,
                axTrusted: axTrusted
            )
        }
    }

    private func tryFocusClaudeDesktopSession(
        target: FocusTarget,
        ancestorApp: NSRunningApplication?,
        hintApp: NSRunningApplication?
    ) -> FocusResult? {
        let resolver = SessionMetadataResolver.shared
        let claudeApp = findRunningApp(bundleID: "com.anthropic.claudefordesktop")
        let isClaudeDesktopHost =
            ancestorApp?.bundleIdentifier == "com.anthropic.claudefordesktop"
            || hintApp?.bundleIdentifier == "com.anthropic.claudefordesktop"
            || (target.hostAppHint?.lowercased().contains("claude") == true)

        // Case 1: Session ID is already a `local_...` Claude Desktop ID
        if let sid = target.sessionID {
            let stripped = sid.hasPrefix("claude-") ? String(sid.dropFirst("claude-".count)) : sid
            if resolver.isLocalClaudeSessionID(stripped) {
                let info = resolver.resolveClaudeDesktopSession(localSessionID: stripped)
                let urlStr = (info?.isCowork == true)
                    ? "claude://claude.ai/cowork/\(stripped)"
                    : "claude://code/continue?session=\(stripped)"
                if let url = URL(string: urlStr), openDeepLink(url, targetApp: claudeApp) {
                    let label = String((info?.title ?? target.projectName).prefix(32))
                    return FocusResult(success: true, message: T("已进入 Claude 会话 · \(label)", "Opened Claude session · \(label)"))
                }
            }
        }

        // Case 2: Resolve CLI UUID -> Claude Desktop `local_...` session ID on disk
        let cliUUID = resolver.extractClaudeSessionUUID(
            sessionID: target.sessionID,
            transcriptPath: target.transcriptPath
        )

        if let cliUUID,
           let localInfo = resolver.resolveClaudeDesktopSession(cliSessionID: cliUUID, forceRefresh: true) {
            let urlStr = localInfo.isCowork
                ? "claude://claude.ai/cowork/\(localInfo.localSessionID)"
                : "claude://code/continue?session=\(localInfo.localSessionID)"
            if let url = URL(string: urlStr), openDeepLink(url, targetApp: claudeApp) {
                let label = String((localInfo.title ?? target.projectName).prefix(32))
                return FocusResult(success: true, message: T("已进入 Claude 会话 · \(label)", "Opened Claude session · \(label)"))
            }
        }

        // Case 3: Hosted in Claude Desktop but local metadata not yet flushed -> use `claude://resume?session=<uuid>`
        if isClaudeDesktopHost, let cliUUID,
           let url = URL(string: "claude://resume?session=\(cliUUID)"),
           openDeepLink(url, targetApp: claudeApp) {
            return FocusResult(success: true, message: T("已进入 Claude 会话 · \(target.projectName)", "Opened Claude session · \(target.projectName)"))
        }

        return nil
    }

    private func tryFocusCodexDesktopSession(
        target: FocusTarget,
        ancestorApp: NSRunningApplication?,
        hintApp: NSRunningApplication?
    ) -> FocusResult? {
        let resolver = SessionMetadataResolver.shared
        let codexApp = findRunningApp(bundleID: "com.openai.codex")
        let isCodexDesktopHost =
            ancestorApp?.bundleIdentifier == "com.openai.codex"
            || hintApp?.bundleIdentifier == "com.openai.codex"
            || codexApp != nil

        guard isCodexDesktopHost,
              let threadID = resolver.extractCodexThreadID(
                  sessionID: target.sessionID,
                  transcriptPath: target.transcriptPath
              ),
              let url = URL(string: "codex://threads/\(threadID)") else {
            return nil
        }

        if openDeepLink(url, targetApp: codexApp) {
            let label = String((target.titleHints.first ?? target.projectName).prefix(32))
            return FocusResult(success: true, message: T("已进入 Codex 会话 · \(label)", "Opened Codex session · \(label)"))
        }
        return nil
    }

    private func tryFocusAntigravityDesktopSession(
        target: FocusTarget,
        ancestorApp: NSRunningApplication?,
        hintApp: NSRunningApplication?,
        axTrusted: Bool
    ) -> FocusResult? {
        let agyApp = ancestorApp.flatMap { Self.desktopAgentBundleIDs.contains($0.bundleIdentifier ?? "") ? $0 : nil }
            ?? hintApp.flatMap { ($0.bundleIdentifier ?? "").hasPrefix("com.google.antigravity") ? $0 : nil }
            ?? findNativeApp(for: .agy)

        guard let agyApp else { return nil }

        let resolver = SessionMetadataResolver.shared
        let convID = resolver.extractAntigravityConversationID(
            sessionID: target.sessionID,
            transcriptPath: target.transcriptPath
        )
        let convInfo = convID.flatMap {
            resolver.resolveAntigravityConversation(conversationID: $0, forceRefresh: true)
        }

        var candidateTitles: [String] = []
        if let t = convInfo?.title, !t.isEmpty { candidateTitles.append(t) }
        if let p = convInfo?.preview, !p.isEmpty, !candidateTitles.contains(p) { candidateTitles.append(p) }
        for h in target.titleHints {
            let trimmed = h.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= 2 && trimmed.lowercased() != "antigravity" && !candidateTitles.contains(trimmed) {
                candidateTitles.append(trimmed)
            }
        }

        let preferredTitle = convInfo?.bestTitle ?? candidateTitles.first
        let displayLabel = String((preferredTitle ?? target.projectName).prefix(30))

        // Activate Antigravity window first
        yieldAndActivate(agyApp)
        if axTrusted {
            enableElectronAccessibility(for: agyApp)
            if let hubWin = findPrimaryAXWindow(for: agyApp, hints: candidateTitles) {
                raiseAXWindow(hubWin, tabElement: nil)
            }
        }

        guard let searchTitle = preferredTitle, !searchTitle.isEmpty else {
            return FocusResult(success: true, message: T("已切换至 Antigravity · \(target.projectName)", "Switched to Antigravity · \(target.projectName)"))
        }

        guard axTrusted else {
            return FocusResult(
                success: true,
                message: T("已切换至 Antigravity（请在设置页开启「辅助功能」以进入具体会话）", "Switched to Antigravity (allow Accessibility in Settings to open the session)")
            )
        }

        // Strategy 0: Already showing this exact Antigravity conversation (even if sidebar is collapsed)
        if let hubWin = findPrimaryAXWindow(for: agyApp, hints: candidateTitles),
           let activeTitle = activeAntigravityConversationTitle(in: hubWin),
           AntigravityConversationMatcher.matchesAny(active: activeTitle, candidates: candidateTitles) {
            return FocusResult(success: true, message: T("已进入 Antigravity 会话 · \(displayLabel)", "Opened Antigravity session · \(displayLabel)"))
        }

        // Strategy A: Instant AX sidebar match & AXPress (zero flicker, zero clipboard touch)
        if let hubWin = findPrimaryAXWindow(for: agyApp, hints: candidateTitles),
           pressAntigravitySidebarItem(in: hubWin, titles: candidateTitles) {
            return FocusResult(success: true, message: T("已进入 Antigravity 会话 · \(displayLabel)", "Opened Antigravity session · \(displayLabel)"))
        }

        // Strategy B: Wait for activation & Electron AX tree, retry active/sidebar check, then Picker fallback
        let pid = agyApp.processIdentifier
        let exactQuery = convInfo?.bestTitle ?? searchTitle
        let titlesCopy = candidateTitles
        pendingNavigationTask = Task { @MainActor [weak self] in
            // Allow Chromium/Electron ~160ms to populate its AX tree and bring the window frontmost
            try? await Task.sleep(nanoseconds: 160_000_000)
            guard !Task.isCancelled, let self else { return }

            let activationDeadline = Date().addingTimeInterval(0.9)
            var retriedActivation = false
            while NSWorkspace.shared.frontmostApplication?.processIdentifier != pid && Date() < activationDeadline {
                guard !Task.isCancelled else { return }
                if !retriedActivation {
                    retriedActivation = true
                    self.yieldAndActivate(agyApp)
                }
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
            guard !Task.isCancelled else { return }

            if let hubWin = self.findPrimaryAXWindow(for: agyApp, hints: titlesCopy) {
                if let activeTitle = self.activeAntigravityConversationTitle(in: hubWin),
                   AntigravityConversationMatcher.matchesAny(active: activeTitle, candidates: titlesCopy) {
                    return
                }
                if self.pressAntigravitySidebarItem(in: hubWin, titles: titlesCopy) {
                    return
                }
            }

            // Conversation may be scrolled out of view or inside a collapsed project -> use Antigravity's Conversation Picker
            await self.navigateAntigravityViaPicker(app: agyApp, pid: pid, query: exactQuery)
        }

        return FocusResult(success: true, message: T("正在进入 Antigravity 会话 · \(displayLabel)", "Opening Antigravity session · \(displayLabel)"))
    }

    // MARK: - Deep Link & Cooperative App Activation

    private func openDeepLink(_ url: URL, targetApp: NSRunningApplication?) -> Bool {
        guard NSWorkspace.shared.urlForApplication(toOpen: url) != nil else {
            return false
        }
        if let app = targetApp {
            yieldAndActivate(app)
        }
        let ok = NSWorkspace.shared.open(url)
        if ok, let app = targetApp {
            app.activate(options: [.activateAllWindows])
        }
        return ok
    }

    private func yieldAndActivate(_ app: NSRunningApplication) {
        NSApp.yieldActivation(to: app)
        app.unhide()
        app.activate(options: [.activateAllWindows])
    }

    private func enableElectronAccessibility(for app: NSRunningApplication) {
        let appElem = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(appElem, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appElem, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }

    // MARK: - Antigravity AX Sidebar Clicking & Picker Fallback

    private func findPrimaryAXWindow(for app: NSRunningApplication, hints: [String]) -> AXUIElement? {
        if let best = findBestAXWindow(for: app, hints: hints) {
            return best.window
        }
        let appElem = AXUIElementCreateApplication(app.processIdentifier)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement],
              !windows.isEmpty else {
            return nil
        }
        // Pick the largest standard window (Hub main window)
        var bestWin: AXUIElement = windows[0]
        var bestArea: CGFloat = -1
        for win in windows {
            let subrole = copyAXString(win, attribute: kAXSubroleAttribute) ?? ""
            if subrole == (kAXStandardWindowSubrole as String) || subrole.isEmpty {
                let frame = copyAXFrame(win) ?? .zero
                let area = frame.width * frame.height
                if area > bestArea {
                    bestArea = area
                    bestWin = win
                }
            }
        }
        return bestWin
    }

    /// Reads the active conversation title from Antigravity's top header breadcrumb
    /// (`AXButton` with description `"Conversation: <title>"`).
    func activeAntigravityConversationTitle(in window: AXUIElement) -> String? {
        let winFrame = copyAXFrame(window)
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var head = 0
        var visited = 0
        let maxNodes = 1600
        let maxDepth = 28

        while head < queue.count && visited < maxNodes {
            let (elem, depth) = queue[head]
            head += 1
            visited += 1
            if depth > maxDepth { continue }

            let role = copyAXString(elem, attribute: kAXRoleAttribute) ?? ""
            if role == (kAXButtonRole as String) {
                let frame = copyAXFrame(elem)
                let inHeader = winFrame.flatMap { wf in
                    frame.map { $0.height > 0 && $0.minY < wf.minY + 56 }
                } ?? true
                if inHeader {
                    for attr in [kAXDescriptionAttribute, kAXTitleAttribute] {
                        if let raw = copyAXString(elem, attribute: attr),
                           let title = AntigravityConversationMatcher.activeTitle(fromHeaderDescription: raw) {
                            return title
                        }
                    }
                }
            }

            if depth < maxDepth {
                for child in copyAXChildren(elem).prefix(60) {
                    queue.append((child, depth + 1))
                }
            }
        }
        return nil
    }

    private func pressAntigravitySidebarItem(in window: AXUIElement, titles: [String]) -> Bool {
        let normalizedTargets = titles
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { $0.count >= 2 }
        guard !normalizedTargets.isEmpty else { return false }

        let winFrame = copyAXFrame(window)
        let sidebarMaxX: CGFloat = winFrame.map { $0.minX + max(360, $0.width * 0.44) } ?? 520

        var bestElement: AXUIElement? = nil
        var bestScore: Int = 0

        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var visited = 0
        let maxNodes = 6000
        let maxDepth = 48

        while !queue.isEmpty && visited < maxNodes {
            let (elem, depth) = queue.removeFirst()
            visited += 1
            if depth > maxDepth { continue }

            let role = copyAXString(elem, attribute: kAXRoleAttribute) ?? ""

            // Skip text inputs and editor content areas
            if role == (kAXTextFieldRole as String) || role == (kAXTextAreaRole as String) {
                continue
            }

            // Collect candidate labels on this element
            let titleText = copyAXString(elem, attribute: kAXTitleAttribute) ?? ""
            let descText = copyAXString(elem, attribute: kAXDescriptionAttribute) ?? ""
            let valText = (role == (kAXStaticTextRole as String))
                ? (copyAXString(elem, attribute: kAXValueAttribute) ?? "")
                : ""

            let texts = [titleText, descText, valText].filter { !$0.isEmpty }
            if !texts.isEmpty {
                let elemFrame = copyAXFrame(elem)
                let inSidebar: Bool = {
                    guard let f = elemFrame, f.width > 0, f.height > 0 else { return false }
                    // Sidebar rows are compact height and sit in the left portion of the window
                    return f.midX <= sidebarMaxX && f.height <= 96
                }()

                // Ignore huge main-canvas text paragraphs or items clearly in the right chat pane
                let clearlyInRightPane: Bool = {
                    guard let f = elemFrame, let wf = winFrame, f.width > 0 else { return false }
                    return f.minX > wf.minX + max(380, wf.width * 0.45)
                }()

                if !clearlyInRightPane {
                    for rawText in texts {
                        // Never click the top breadcrumb header ("Conversation: ..." / "Project: ...")
                        if AntigravityConversationMatcher.isHeaderBreadcrumb(
                            frame: elemFrame,
                            windowFrame: winFrame,
                            label: rawText
                        ) {
                            continue
                        }
                        let score = scoreConversationLabel(rawText, targets: normalizedTargets)
                        if score >= 110 {
                            let total = score + (inSidebar ? 45 : 0)
                            if total > bestScore {
                                bestScore = total
                                bestElement = elem
                            }
                        }
                    }
                }
            }

            if depth < maxDepth {
                let children = copyAXChildren(elem)
                if !children.isEmpty {
                    for child in children.prefix(80) {
                        queue.append((child, depth + 1))
                    }
                }
            }
        }

        guard let matched = bestElement, bestScore >= 130 else {
            return false
        }

        return pressClickableSelfOrAncestor(matched)
    }

    private func scoreConversationLabel(_ raw: String, targets: [String]) -> Int {
        let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard candidate.count >= 2, candidate.count <= 260 else { return 0 }

        var best = 0
        for (idx, target) in targets.enumerated() {
            let rankBonus = max(0, 20 - idx * 8)
            if candidate == target {
                best = max(best, 200 + rankBonus)
            } else if candidate.hasPrefix(target) || target.hasPrefix(candidate) {
                let shorter = min(candidate.count, target.count)
                if shorter >= 6 || Double(shorter) / Double(max(candidate.count, target.count)) >= 0.7 {
                    best = max(best, 160 + rankBonus)
                }
            } else if candidate.contains(target) && target.count >= 4 {
                best = max(best, 135 + rankBonus)
            } else if target.contains(candidate) && candidate.count >= 8 {
                best = max(best, 120 + rankBonus)
            }
        }
        return best
    }

    private func pressClickableSelfOrAncestor(_ element: AXUIElement) -> Bool {
        var current: AXUIElement? = element
        for _ in 0..<8 {
            guard let elem = current else { break }
            let role = copyAXString(elem, attribute: kAXRoleAttribute) ?? ""
            let actions = copyAXActions(elem)
            let isInteractiveRole =
                role == (kAXButtonRole as String)
                || role == "AXLink"
                || role == (kAXRowRole as String)
                || role == (kAXCellRole as String)
                || role == (kAXRadioButtonRole as String)
                || role == (kAXMenuItemRole as String)

            if isInteractiveRole && actions.contains(kAXPressAction as String) {
                if AXUIElementPerformAction(elem, kAXPressAction as CFString) == .success {
                    return true
                }
            }

            current = copyAXParent(elem)
        }

        // Second pass: accept AXGroup / AXStaticText that explicitly supports AXPress
        current = element
        for _ in 0..<6 {
            guard let elem = current else { break }
            let actions = copyAXActions(elem)
            if actions.contains(kAXPressAction as String) {
                if AXUIElementPerformAction(elem, kAXPressAction as CFString) == .success {
                    return true
                }
            }
            current = copyAXParent(elem)
        }

        return false
    }

    private func findAXButton(in window: AXUIElement, matchingLabel targetLabel: String) -> AXUIElement? {
        let lowerTarget = targetLabel.lowercased()
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var visited = 0

        while !queue.isEmpty && visited < 1200 {
            let (elem, depth) = queue.removeFirst()
            visited += 1
            if depth > 20 { continue }

            let role = copyAXString(elem, attribute: kAXRoleAttribute) ?? ""
            if role == (kAXButtonRole as String) {
                let desc = (copyAXString(elem, attribute: kAXDescriptionAttribute) ?? "").lowercased()
                let title = (copyAXString(elem, attribute: kAXTitleAttribute) ?? "").lowercased()
                if desc == lowerTarget || title == lowerTarget {
                    return elem
                }
            }

            if depth < 48 {
                for child in copyAXChildren(elem).prefix(60) {
                    queue.append((child, depth + 1))
                }
            }
        }
        return nil
    }

    /// Fallback for Antigravity when a conversation is collapsed/scrolled out of the sidebar:
    /// opens Antigravity's Conversation Picker ("Search Conversations" button or ⌘K), pastes the
    /// exact conversation title (restoring clipboard afterward), and presses Return.
    private func navigateAntigravityViaPicker(app: NSRunningApplication, pid: Int32, query: String) async {
        guard !Task.isCancelled else { return }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            return
        }

        // Open Conversation Picker via AX "Search Conversations" button if available, else ⌘K
        var openedViaAX = false
        if let hubWin = findPrimaryAXWindow(for: app, hints: []),
           let searchBtn = findAXButton(in: hubWin, matchingLabel: "Search Conversations") {
            openedViaAX = (AXUIElementPerformAction(searchBtn, kAXPressAction as CFString) == .success)
        }
        if !openedViaAX {
            postKeyCombo(keyCode: CGKeyCode(kVK_ANSI_K), flags: .maskCommand)
        }

        try? await Task.sleep(nanoseconds: 180_000_000)
        guard !Task.isCancelled,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            return
        }

        // Preserve user clipboard, paste exact conversation title so React controlled inputs update cleanly
        let pb = NSPasteboard.general
        let savedString = pb.string(forType: .string)
        let savedChangeCount: Int

        pb.clearContents()
        pb.setString(query, forType: .string)
        savedChangeCount = pb.changeCount

        postKeyCombo(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)

        try? await Task.sleep(nanoseconds: 260_000_000)
        if !Task.isCancelled,
           NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
            postKeyCombo(keyCode: CGKeyCode(kVK_Return), flags: [])
        }

        try? await Task.sleep(nanoseconds: 220_000_000)
        // Restore previous clipboard only if nobody else modified it in the meantime
        if pb.changeCount == savedChangeCount {
            pb.clearContents()
            if let savedString {
                pb.setString(savedString, forType: .string)
            }
        }
    }

    private func postKeyCombo(keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let src = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else {
            return
        }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    // MARK: - App Activation + Exact Window & Tab Focusing

    private func activateSpecificWindow(
        app: NSRunningApplication,
        target: FocusTarget,
        tty: String?,
        axTrusted: Bool
    ) -> FocusResult {
        let bundleID = app.bundleIdentifier ?? ""
        let appName = app.localizedName ?? "App"

        // Exact TTY tab selection for iTerm2 & Apple Terminal
        if bundleID == "com.googlecode.iterm2", let tty {
            if focusITerm2Tab(tty: tty) {
                return FocusResult(success: true, message: T("已定位 iTerm2 标签 · \(target.projectName)", "Opened iTerm2 tab · \(target.projectName)"))
            }
        } else if bundleID == "com.apple.Terminal", let tty {
            if focusTerminalTab(tty: tty) {
                return FocusResult(success: true, message: T("已定位 Terminal 标签 · \(target.projectName)", "Opened Terminal tab · \(target.projectName)"))
            }
        }

        yieldAndActivate(app)

        if axTrusted {
            if let best = findBestAXWindow(for: app, hints: target.titleHints) {
                raiseAXWindow(best.window, tabElement: best.tab)
                let titleLabel = best.matchedTitle.isEmpty ? target.projectName : String(best.matchedTitle.prefix(34))
                return FocusResult(success: true, message: T("已定位 \(appName) · \(titleLabel)", "Opened \(appName) · \(titleLabel)"))
            }
            return FocusResult(success: true, message: T("已切换至 \(appName) · \(target.projectName)", "Switched to \(appName) · \(target.projectName)"))
        } else {
            return FocusResult(success: true, message: T("已切换至 \(appName)（开启辅助功能可精准切到具体窗口）", "Switched to \(appName) (allow Accessibility to pick the exact window)"))
        }
    }

    // MARK: - Native AXUIElement Window & Tab Scoring

    private struct AXWindowCandidate {
        let window: AXUIElement
        let tab: AXUIElement?
        let matchedTitle: String
        let score: Int
    }

    private struct CrossAppWindowMatch {
        let app: NSRunningApplication
        let axWindow: AXUIElement?
        let axTab: AXUIElement?
        let matchedTitle: String
        let score: Int
    }

    private func findBestWindowMatchAcrossApps(target: FocusTarget, axTrusted: Bool) -> CrossAppWindowMatch? {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let preferredBundles = prioritizedBundleIDs(for: target.agent)

        // Prioritize known coding/terminal apps first, exclude AgentPulse & Finder
        let candidates = running.filter { app in
            guard let bid = app.bundleIdentifier else { return false }
            if bid == Bundle.main.bundleIdentifier || bid == "com.apple.finder" { return false }
            return preferredBundles.contains(bid) || Self.knownHostBundleIDs.contains(bid)
        }

        var bestMatch: CrossAppWindowMatch? = nil

        if axTrusted {
            for app in candidates {
                let appBonus = appAffinityBonus(app: app, agent: target.agent)
                if let winMatch = findBestAXWindow(for: app, hints: target.titleHints), winMatch.score > 0 {
                    let total = winMatch.score + appBonus
                    if bestMatch == nil || total > bestMatch!.score {
                        bestMatch = CrossAppWindowMatch(
                            app: app,
                            axWindow: winMatch.window,
                            axTab: winMatch.tab,
                            matchedTitle: winMatch.matchedTitle,
                            score: total
                        )
                    }
                }
            }
            if bestMatch != nil {
                return bestMatch
            }
        }

        // Fallback via CGWindowListCopyWindowInfo
        if let windowList = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            let appByPID = Dictionary(uniqueKeysWithValues: candidates.map { ($0.processIdentifier, $0) })
            for info in windowList {
                guard let ownerPID = info[kCGWindowOwnerPID as String] as? Int32,
                      let app = appByPID[ownerPID],
                      let title = info[kCGWindowName as String] as? String,
                      !title.isEmpty else {
                    continue
                }
                let s = scoreTitle(title, against: target.titleHints)
                if s > 0 {
                    let total = s + appAffinityBonus(app: app, agent: target.agent)
                    if bestMatch == nil || total > bestMatch!.score {
                        bestMatch = CrossAppWindowMatch(
                            app: app,
                            axWindow: nil,
                            axTab: nil,
                            matchedTitle: title,
                            score: total
                        )
                    }
                }
            }
        }

        return bestMatch
    }

    private func findBestAXWindow(for app: NSRunningApplication, hints: [String]) -> AXWindowCandidate? {
        let appElem = AXUIElementCreateApplication(app.processIdentifier)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement],
              !windows.isEmpty else {
            return nil
        }

        var best: AXWindowCandidate? = nil

        for win in windows {
            let winTitle = copyAXString(win, attribute: kAXTitleAttribute) ?? ""
            let winScore = scoreTitle(winTitle, against: hints)
            if winScore > 0 && (best == nil || winScore > best!.score) {
                best = AXWindowCandidate(window: win, tab: nil, matchedTitle: winTitle, score: winScore)
            }

            // Also inspect native tab groups (Ghostty, Warp, Terminal, Cursor, Xcode, etc.)
            for tab in findTabs(in: win) {
                let tabTitle = copyAXString(tab, attribute: kAXTitleAttribute)
                    ?? copyAXString(tab, attribute: kAXDescriptionAttribute)
                    ?? ""
                let tabScore = scoreTitle(tabTitle, against: hints)
                if tabScore > 0 {
                    let boosted = tabScore + 5
                    if best == nil || boosted > best!.score {
                        best = AXWindowCandidate(window: win, tab: tab, matchedTitle: tabTitle, score: boosted)
                    }
                }
            }
        }

        return best
    }

    private func findTabs(in window: AXUIElement) -> [AXUIElement] {
        var found: [AXUIElement] = []
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var visitedCount = 0

        while !queue.isEmpty && visitedCount < 90 {
            let (elem, depth) = queue.removeFirst()
            visitedCount += 1
            if depth > 4 { continue }

            let role = copyAXString(elem, attribute: kAXRoleAttribute) ?? ""
            if role == (kAXTabGroupRole as String) {
                for child in copyAXChildren(elem) {
                    let childRole = copyAXString(child, attribute: kAXRoleAttribute) ?? ""
                    if childRole == (kAXRadioButtonRole as String) || childRole == "AXTab" {
                        found.append(child)
                    }
                }
                continue
            }

            if depth < 4 {
                for child in copyAXChildren(elem).prefix(20) {
                    queue.append((child, depth + 1))
                }
            }
        }
        return found
    }

    private func raiseAXWindow(_ window: AXUIElement, tabElement: AXUIElement?) {
        // Un-minimize if the target window is sitting in the Dock
        var minRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minRef) == .success,
           let minimized = minRef as? Bool, minimized {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }

        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)

        if let tab = tabElement {
            AXUIElementPerformAction(tab, kAXPressAction as CFString)
        }
    }

    // MARK: - AX Attribute Helpers

    private func copyAXString(_ element: AXUIElement, attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private func copyAXChildren(_ element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
              let list = value as? [AXUIElement] else {
            return []
        }
        return list
    }

    private func copyAXParent(_ element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &value) == .success,
              let val = value,
              CFGetTypeID(val) == AXUIElementGetTypeID() else {
            return nil
        }
        return (val as! AXUIElement)
    }

    private func copyAXActions(_ element: AXUIElement) -> [String] {
        var namesRef: CFArray?
        guard AXUIElementCopyActionNames(element, &namesRef) == .success,
              let names = namesRef as? [String] else {
            return []
        }
        return names
    }

    private func copyAXFrame(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef,
              let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }

    // MARK: - Hint Scoring & App Matching

    private func buildTitleHints(primary: [String?], cwd: String?) -> [String] {
        var raw: [String] = []
        for item in primary {
            if let s = item?.trimmingCharacters(in: .whitespacesAndNewlines), s.count >= 2 {
                if !s.hasPrefix("<system-reminder>") {
                    raw.append(s)
                }
            }
        }
        if let cwd, !cwd.isEmpty {
            let url = URL(fileURLWithPath: cwd).standardizedFileURL
            let leaf = url.lastPathComponent
            let parent = url.deletingLastPathComponent().lastPathComponent
            if leaf.count >= 2 { raw.append(leaf) }
            if parent.count >= 2 && parent != "/" && parent != "Users" {
                raw.append("\(parent)/\(leaf)")
                raw.append(parent)
            }
        }

        // Deduplicate preserving priority order
        var seen = Set<String>()
        var result: [String] = []
        for h in raw {
            let key = h.lowercased()
            if !seen.contains(key) {
                seen.insert(key)
                result.append(h)
            }
        }
        return result
    }

    private func scoreTitle(_ title: String, against hints: [String]) -> Int {
        let lowerTitle = title.lowercased()
        guard !lowerTitle.isEmpty else { return 0 }

        var best = 0
        for (idx, hint) in hints.enumerated() {
            let h = hint.lowercased()
            guard h.count >= 2 else { continue }
            let weight = max(20, 100 - idx * 15)

            if lowerTitle == h {
                best = max(best, weight + 40)
            } else if lowerTitle.contains(h) {
                best = max(best, weight + min(25, h.count))
            } else if h.count >= 12 {
                let prefix = String(h.prefix(12))
                if lowerTitle.contains(prefix) {
                    best = max(best, weight)
                }
            }
        }
        return best
    }

    private func prioritizedBundleIDs(for agent: AgentKind) -> [String] {
        switch agent {
        case .agy:
            return ["com.google.antigravity", "com.google.antigravity.ide", "com.mitchellh.ghostty", "dev.warp.Warp-Stable", "com.googlecode.iterm2", "com.apple.Terminal"]
        case .claude:
            return ["com.anthropic.claudefordesktop", "com.mitchellh.ghostty", "dev.warp.Warp-Stable", "com.googlecode.iterm2", "com.apple.Terminal", "com.todesktop.230313mzl4w4u92", "com.t3tools.t3code", "com.microsoft.VSCode"]
        case .codex:
            return ["com.openai.codex", "com.t3tools.t3code", "com.mitchellh.ghostty", "dev.warp.Warp-Stable", "com.googlecode.iterm2", "com.apple.Terminal", "com.todesktop.230313mzl4w4u92", "com.microsoft.VSCode"]
        }
    }

    private func appAffinityBonus(app: NSRunningApplication, agent: AgentKind) -> Int {
        guard let bid = app.bundleIdentifier else { return 0 }
        switch agent {
        case .agy where bid.hasPrefix("com.google.antigravity"): return 35
        case .claude where bid == "com.anthropic.claudefordesktop": return 25
        case .codex where bid == "com.openai.codex" || bid == "com.t3tools.t3code": return 25
        default: return 0
        }
    }

    private func findRunningApp(bundleID: String) -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first {
            $0.activationPolicy == .regular && $0.bundleIdentifier == bundleID
        }
    }

    /// True when the app hosting this session (terminal, IDE, desktop app) is the frontmost app,
    /// i.e. the user is most likely already looking at it.
    func isFrontmost(hostHint: String?, agent: AgentKind? = nil) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else {
            return false
        }
        if let hint = hostHint, !hint.isEmpty,
           let app = resolveApp(fromHostHint: hint) {
            return app.processIdentifier == front.processIdentifier
        }
        if let agent, let nativeApp = findNativeApp(for: agent) {
            return nativeApp.processIdentifier == front.processIdentifier
        }
        return false
    }

    private func resolveApp(fromHostHint hint: String) -> NSRunningApplication? {
        let lower = hint.lowercased()
        let bundleMap: [(String, [String])] = [
            ("ghostty", ["com.mitchellh.ghostty"]),
            ("warp", ["dev.warp.Warp-Stable"]),
            ("iterm", ["com.googlecode.iterm2"]),
            ("apple_terminal", ["com.apple.Terminal"]),
            ("terminal", ["com.apple.Terminal"]),
            ("cursor", ["com.todesktop.230313mzl4w4u92"]),
            ("antigravity", ["com.google.antigravity", "com.google.antigravity.ide"]),
            ("paseo", ["sh.paseo.desktop"]),
            ("t3", ["com.t3tools.t3code"]),
            ("claude", ["com.anthropic.claudefordesktop"]),
            ("codex", ["com.openai.codex"]),
            ("chatgpt", ["com.openai.codex"]),
            ("vscode", ["com.microsoft.VSCode"]),
            ("visual studio code", ["com.microsoft.VSCode"]),
            ("wezterm", ["com.github.wez.wezterm"]),
            ("kitty", ["net.kovidgoyal.kitty"]),
            ("alacritty", ["org.alacritty"])
        ]

        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        for (token, bids) in bundleMap where lower.contains(token) {
            if let app = running.first(where: { app in
                guard let bid = app.bundleIdentifier else { return false }
                return bids.contains(bid)
            }) {
                return app
            }
        }
        return running.first(where: { ($0.localizedName ?? "").localizedCaseInsensitiveContains(hint) })
    }

    private func findNativeApp(for agent: AgentKind) -> NSRunningApplication? {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let targets: [String]
        switch agent {
        case .agy:    targets = ["com.google.antigravity", "com.google.antigravity.ide"]
        case .claude: targets = ["com.anthropic.claudefordesktop"]
        case .codex:  targets = ["com.openai.codex", "com.t3tools.t3code"]
        }
        for bid in targets {
            if let app = running.first(where: { $0.bundleIdentifier == bid }) {
                return app
            }
        }
        return nil
    }

    private func findFirstRunningHostApp() -> NSRunningApplication? {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        for bid in Self.knownHostBundleIDs {
            if let app = running.first(where: { $0.bundleIdentifier == bid }) {
                return app
            }
        }
        return nil
    }

    // MARK: - Process Tree, TTY & Terminal-Specific Tab Switching

    private func resolveTTY(for pid: Int32) -> String? {
        guard let out = runCommand("/bin/ps", args: ["-o", "tty=", "-p", "\(pid)"]) else { return nil }
        let tty = out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tty.isEmpty, tty != "??", tty != "?" else { return nil }
        return tty.hasPrefix("/dev/") ? tty : "/dev/\(tty)"
    }

    private func findHostApplication(for startPID: Int32) -> NSRunningApplication? {
        let runningByPID = Dictionary(
            uniqueKeysWithValues: NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0) }
        )

        var current = startPID
        var visited = Set<Int32>()

        for _ in 0..<24 {
            guard current > 1, !visited.contains(current) else { break }
            visited.insert(current)

            if let app = runningByPID[current] {
                if app.activationPolicy == .regular {
                    return app
                }
                if let bid = app.bundleIdentifier, bid.hasPrefix("sh.paseo.desktop"),
                   let paseo = findRunningApp(bundleID: "sh.paseo.desktop") {
                    return paseo
                }
            }

            guard let ppidStr = runCommand("/bin/ps", args: ["-o", "ppid=", "-p", "\(current)"]),
                  let ppid = Int32(ppidStr.trimmingCharacters(in: .whitespacesAndNewlines)),
                  ppid > 1 else {
                break
            }
            current = ppid
        }
        return nil
    }

    private func isInsideTmux(pid: Int32) -> Bool {
        var current = pid
        for _ in 0..<12 {
            guard current > 1,
                  let out = runCommand("/bin/ps", args: ["-o", "ppid=,comm=", "-p", "\(current)"]) else {
                break
            }
            let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().contains("tmux") {
                return true
            }
            let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            guard let ppid = parts.first.flatMap({ Int32($0) }), ppid > 1 else { break }
            current = ppid
        }
        return false
    }

    private func switchTmuxPane(targetPane: String) {
        _ = runCommand("/usr/bin/env", args: ["tmux", "switch-client", "-t", targetPane])
        _ = runCommand("/usr/bin/env", args: ["tmux", "select-window", "-t", targetPane])
        _ = runCommand("/usr/bin/env", args: ["tmux", "select-pane", "-t", targetPane])
    }

    private func lookupTmuxPane(forTTY tty: String) -> String? {
        guard let out = runCommand("/usr/bin/env", args: ["tmux", "list-panes", "-a", "-F", "#{pane_tty} #{session_name}:#{window_index}.#{pane_index}"]) else {
            return nil
        }
        for line in out.split(separator: "\n") {
            let parts = line.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            if parts.count == 2, String(parts[0]) == tty {
                return String(parts[1])
            }
        }
        return nil
    }

    private func switchTmuxPane(forTTY tty: String) {
        if let pane = lookupTmuxPane(forTTY: tty) {
            switchTmuxPane(targetPane: pane)
        }
    }

    private func focusITerm2Tab(tty: String) -> Bool {
        let escaped = escapeAppleScript(tty)
        let script = """
        tell application "iTerm2"
            repeat with w in windows
                repeat with t in tabs of w
                    repeat with s in sessions of t
                        if (tty of s) is "\(escaped)" then
                            select w
                            select t
                            select s
                            activate
                            return "OK"
                        end if
                    end repeat
                end repeat
            end repeat
        end tell
        return "MISS"
        """
        return runAppleScript(script)?.trimmingCharacters(in: .whitespacesAndNewlines) == "OK"
    }

    private func focusTerminalTab(tty: String) -> Bool {
        let escaped = escapeAppleScript(tty)
        let script = """
        tell application "Terminal"
            repeat with w in windows
                repeat with t in tabs of w
                    if (tty of t) is "\(escaped)" then
                        set selected of t to true
                        set index of w to 1
                        activate
                        return "OK"
                    end if
                end repeat
            end repeat
        end tell
        return "MISS"
        """
        return runAppleScript(script)?.trimmingCharacters(in: .whitespacesAndNewlines) == "OK"
    }

    // MARK: - Helpers

    private func escapeAppleScript(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
         .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private func runAppleScript(_ source: String) -> String? {
        runCommand("/usr/bin/osascript", args: ["-e", source])
    }

    private func runCommand(_ executable: String, args: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args

        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }

        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8)
    }
}

/// Pure, testable matching helpers for Antigravity Desktop's conversation header & sidebar labels.
enum AntigravityConversationMatcher {
    private static let conversationPrefix = "conversation:"
    private static let projectPrefix = "project:"

    static func activeTitle(fromHeaderDescription raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix(conversationPrefix) else { return nil }
        let suffix = trimmed.dropFirst(conversationPrefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return suffix.isEmpty ? nil : suffix
    }

    static func isHeaderBreadcrumb(frame: CGRect?, windowFrame: CGRect?, label: String) -> Bool {
        let lower = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix(conversationPrefix) || lower.hasPrefix(projectPrefix) {
            return true
        }
        if let f = frame, let wf = windowFrame, f.height > 0, f.minY < wf.minY + 56 {
            return true
        }
        return false
    }

    static func titlesMatch(active: String, expected: String) -> Bool {
        let lhs = normalize(active)
        let rhs = normalize(expected)
        guard lhs.count >= 2, rhs.count >= 2 else { return false }
        if lhs == rhs { return true }
        if lhs.hasPrefix(rhs) || rhs.hasPrefix(lhs) {
            let shorter = min(lhs.count, rhs.count)
            let longer = max(lhs.count, rhs.count)
            return shorter >= 6 || Double(shorter) / Double(longer) >= 0.7
        }
        return false
    }

    static func matchesAny(active: String, candidates: [String]) -> Bool {
        candidates.contains { titlesMatch(active: active, expected: $0) }
    }

    private static func normalize(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while text.hasSuffix("...") {
            text = String(text.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        while text.hasSuffix("…") {
            text = String(text.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }
}
