import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

/// How user-triggered replies (option clicks & typed peek replies) are delivered to the target session.
enum ReplyDeliveryMode: String, Codable, CaseIterable, Identifiable {
    /// Release Stop hook, switch to the target session, and paste/send as a real user chat bubble.
    case visibleChat = "visible_chat"
    case background = "background"
    /// Inject reply silently through the active Stop hook (no chat bubble; stays in background).
    case silentHook = "silent_hook"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .visibleChat: return T("切窗发送", "Through its window")
        case .background: return T("后台直送", "In the background")
        case .silentHook:  return T("静默 Hook 注入（不切窗口）", "Silent hook")
        }
    }

    var shortLabel: String {
        switch self {
        case .visibleChat: return T("聊天气泡", "Chat message")
        case .background: return T("后台直送", "In the background")
        case .silentHook:  return T("静默 Hook", "Silent hook")
        }
    }

    var subtitle: String {
        switch self {
        case .background:
            return T("手动回复直接发往原会话，不切窗口、不改剪贴板。Codex 只读，Claude 禁用工具；终端里打开的 Codex 会话和 T3 Code 沿用原会话权限，可能修改文件；打开中的 Claude 与 Antigravity 会切回原窗口发送。会话正在使用、需要审批或无法核对时保留待处理。", "Replies go straight to the session without switching windows or touching the clipboard. Codex runs read-only and Claude runs without tools. Codex sessions open in a terminal, and T3 Code, keep their own permissions and may change files. Open Claude and Antigravity sessions are sent through their own window. If a session is busy, needs approval or cannot be checked, the question stays open.")
        case .visibleChat:
            return T("不阻塞原会话结束；点击回复后切到目标会话并自动粘贴发送（支持 Claude / Codex / Antigravity / tmux）；未适配应用自动降级为复制粘贴", "Never holds the session open. Switches to its window, then pastes and sends (Claude, Codex, Antigravity and tmux). In other apps it copies the text for you to paste.")
        case .silentHook:
            return T("通过 Stop hook 后台静默回注，不切换窗口也不显示用户气泡；待拍板期间会保持 Stop hook 挂起（原会话显示运行中），且审批/授权类指令可能被宿主忽略", "Replies through the Stop hook, with no window switch and no message shown. The session looks busy until you answer, and it may ignore approvals sent this way.")
        }
    }
}

enum ReplyDeliveryOutcome: Equatable {
    case sentViaTmux(pane: String)
    case sentViaUI(appName: String)
    case copiedAndFocused(appName: String?, reason: String)
    case copiedOnly(reason: String)

    var didDeliverAsBubble: Bool {
        switch self {
        case .sentViaTmux, .sentViaUI: return true
        case .copiedAndFocused, .copiedOnly: return false
        }
    }
}

enum SupportedDesktopChatHost: Equatable {
    case claudeDesktop
    case codexDesktop
    case antigravity
    case paseo

    var displayName: String {
        switch self {
        case .claudeDesktop: return "Claude"
        case .codexDesktop:  return "Codex"
        case .antigravity:   return "Antigravity"
        case .paseo:         return "Paseo"
        }
    }

    /// Initial settle delay after switching sessions before probing the AX tree.
    var initialSwitchDelayNs: UInt64 {
        switch self {
        case .claudeDesktop: return 280_000_000
        case .codexDesktop:  return 280_000_000
        case .antigravity:   return 240_000_000
        case .paseo:         return 260_000_000
        }
    }

    static func detect(bundleID: String) -> SupportedDesktopChatHost? {
        switch bundleID {
        case "com.anthropic.claudefordesktop":
            return .claudeDesktop
        case "com.openai.codex", "com.t3tools.t3code":
            return .codexDesktop
        case "com.google.antigravity", "com.google.antigravity.ide":
            return .antigravity
        case "sh.paseo.desktop":
            return .paseo
        default:
            return nil
        }
    }
}

/// Pure, testable metadata snapshot of an AX input candidate inside a host window.
struct ChatInputCandidateMetadata: Equatable {
    let role: String
    let subrole: String
    let title: String
    let description: String
    let placeholder: String
    let frame: CGRect
    let isEnabled: Bool
    let isFocused: Bool
}

enum ChatInputScorer {
    static let minimumConfidenceScore = 55

    private static let excludedKeywords: [String] = [
        "search", "find", "filter", "command palette", "palette", "quick open", "go to",
        "搜索", "查找", "筛选", "命令面板"
    ]

    private static let chatKeywords: [String] = [
        "reply", "message", "ask", "claude", "codex", "prompt", "chat", "follow",
        "anything", "something", "type", "instruction", "send",
        "回复", "消息", "提问", "输入", "继续", "告诉"
    ]

    /// Scores how likely `candidate` is the bottom chat composer (and NOT a search bar,
    /// sidebar filter, top toolbar field, or full-height code editor).
    /// Returns `nil` when the candidate is disqualified.
    static func score(
        _ candidate: ChatInputCandidateMetadata,
        inWindowFrame winFrame: CGRect,
        host: SupportedDesktopChatHost
    ) -> Int? {
        guard candidate.isEnabled else { return nil }
        guard candidate.role == "AXTextArea" || candidate.role == "AXTextField" else { return nil }
        guard candidate.subrole != "AXSearchField" else { return nil }

        let f = candidate.frame
        guard f.width >= 120, f.height >= 18 else { return nil }
        guard winFrame.width > 0, winFrame.height > 0 else { return nil }

        // Disqualify elements outside the window bounds
        guard f.maxX > winFrame.minX, f.minX < winFrame.maxX,
              f.maxY > winFrame.minY, f.minY < winFrame.maxY else {
            return nil
        }

        // Disqualify search / command palette / filter fields by label
        let combinedLabel = "\(candidate.title) \(candidate.description) \(candidate.placeholder)".lowercased()
        if excludedKeywords.contains(where: { combinedLabel.contains($0) }) {
            return nil
        }

        // Disqualify top toolbar / header fields
        if f.minY < winFrame.minY + 72 {
            return nil
        }

        // Disqualify narrow left sidebar inputs (e.g. session filter box)
        if f.maxX < winFrame.minX + winFrame.width * 0.25 {
            return nil
        }

        // Disqualify tall code editors (especially in Antigravity IDE or split panes)
        if f.height > winFrame.height * 0.45 {
            return nil
        }

        var points = 0

        if candidate.role == "AXTextArea" {
            points += 25
        } else {
            // AXTextField is only acceptable if it sits near the bottom and looks like a chat box
            points += 5
        }

        // Vertical position: chat composers live in the lower portion of the window
        let relMidY = (f.midY - winFrame.minY) / winFrame.height
        if relMidY >= 0.65 {
            points += 65
        } else if relMidY >= 0.48 {
            points += 35
        } else {
            // Upper half of the window is almost never the chat composer
            points -= 30
        }

        // Reasonable composer height (single-line Electron composers like Claude Desktop can be ~21px)
        if f.height >= 18 && f.height <= 260 {
            points += 10
        }

        // Reasonable width relative to window
        if f.width >= winFrame.width * 0.28 {
            points += 15
        }

        // Chat-related placeholder / aria-label boost
        if chatKeywords.contains(where: { combinedLabel.contains($0) }) {
            points += 35
        }

        if candidate.isFocused {
            points += 10
        }

        // Antigravity IDE can have a bottom terminal or panel; prefer right/center composer with chat cue
        if host == .antigravity && candidate.role == "AXTextField" && !chatKeywords.contains(where: { combinedLabel.contains($0) }) {
            points -= 25
        }

        return points >= minimumConfidenceScore ? points : nil
    }
}

/// Delivers a user's reply as a real visible chat message (chat bubble) into supported hosts:
/// - `tmux` panes (background `tmux load-buffer` + bracketed `paste-buffer` + `Enter`, zero focus steal)
/// - `Claude Desktop`, `Codex Desktop`, and `Antigravity` (focus session -> verify frontmost ->
///   locate bottom chat composer via AX -> paste with clipboard preservation -> Return)
/// - Unsupported hosts (IDEs, unknown apps) or any verification failure: NEVER blind-types;
///   safely falls back to copying the reply to the clipboard and focusing the window.
@MainActor
final class SessionReplySender {
    func deliver(
        text: String,
        target: SessionFocuser.FocusTarget,
        focuser: SessionFocuser,
        hadLiveGate: Bool
    ) async -> ReplyDeliveryOutcome {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .copiedOnly(reason: T("回复内容为空", "The reply is empty"))
        }

        // Wait briefly if we just released a live Stop hook so the host finishes wrapping up the turn.
        if hadLiveGate {
            try? await Task.sleep(nanoseconds: 250_000_000)
        }

        // 1. Background tmux delivery (zero focus steal, zero clipboard touch)
        if let pane = focuser.resolveTmuxPane(for: target), !pane.isEmpty {
            if sendViaTmux(text: trimmed, pane: pane) {
                AppLogger.shared.info("Delivered visible reply via tmux pane=\(pane)", category: "reply")
                return .sentViaTmux(pane: pane)
            }
            AppLogger.shared.warn("tmux delivery failed for pane=\(pane); falling back to clipboard", category: "reply")
        }

        // 2. Focus target session window / page
        let focusResult = focuser.focus(target: target)
        await focuser.awaitPendingNavigation()

        // 3. Identify target desktop app and check if it is a supported chat host
        let resolvedHost = focuser.resolveTargetApplication(for: target)
        guard let hostApp = resolvedHost,
              let bundleID = hostApp.bundleIdentifier,
              let desktopHost = SupportedDesktopChatHost.detect(bundleID: bundleID) else {
            copyToPasteboard(trimmed)
            let name = resolvedHost?.localizedName ?? target.hostAppHint
            AppLogger.shared.warn(
                "Unsupported desktop chat host: bundleID=\(resolvedHost?.bundleIdentifier ?? "nil") hint=\(target.hostAppHint ?? "nil") agent=\(target.agent.rawValue)",
                category: "reply"
            )
            if focusResult.success {
                return .copiedAndFocused(appName: name, reason: T("该应用暂未启用自动发送，已复制回复，请 ⌘V 发送", "This app does not support automatic sending. The reply is copied. Paste it with ⌘V."))
            }
            return .copiedOnly(reason: T("未找到支持自动发送的窗口，已复制到剪贴板", "No window that supports automatic sending. The reply is on the clipboard."))
        }

        // 4. Require macOS Accessibility permission — never blind-paste without locating the chat box
        guard SessionFocuser.hasAccessibilityPermission else {
            copyToPasteboard(trimmed)
            AppLogger.shared.warn(
                "Accessibility permission not trusted (AXIsProcessTrusted=false); falling back to clipboard for \(desktopHost.displayName)",
                category: "reply"
            )
            return .copiedAndFocused(
                appName: desktopHost.displayName,
                reason: T("未开启辅助功能权限（重建应用后需重新勾选），已复制并切回 \(desktopHost.displayName)，请 ⌘V 发送", "Accessibility is off (tick it again after a rebuild). The reply is copied and \(desktopHost.displayName) is open. Paste it with ⌘V.")
            )
        }

        // 5. Enable Electron AX tree and wait for target app activation (deep-link open is async)
        let pid = hostApp.processIdentifier
        enableElectronAccessibility(pid: pid)

        let becameFrontmost = await waitForFrontmost(app: hostApp, pid: pid, timeout: 1.2)
        guard becameFrontmost else {
            copyToPasteboard(trimmed)
            let actualFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"
            AppLogger.shared.warn(
                "Target \(desktopHost.displayName) (pid=\(pid)) did not become frontmost within timeout; front=\(actualFront)",
                category: "reply"
            )
            return .copiedOnly(reason: T("未能切换到 \(desktopHost.displayName) 前台，已复制回复，请手动粘贴", "Could not bring \(desktopHost.displayName) forward. The reply is copied for you to paste."))
        }

        try? await Task.sleep(nanoseconds: desktopHost.initialSwitchDelayNs)

        let expectedAntigravityTitle: String? = {
            guard desktopHost == .antigravity,
                  let convID = SessionMetadataResolver.shared.extractAntigravityConversationID(
                      sessionID: target.sessionID,
                      transcriptPath: target.transcriptPath
                  ) else { return nil }
            return SessionMetadataResolver.shared.resolveAntigravityConversation(conversationID: convID)?.title
        }()

        let deadline = Date().addingTimeInterval(2.2)
        var matchedInput: (element: AXUIElement, frame: CGRect)? = nil
        var lastScanStats = AXScanStats()
        var lastMismatchedAntigravityTitle: String? = nil

        while Date() < deadline {
            // Abort immediately if the user switched away to another app after activation
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                copyToPasteboard(trimmed)
                let actualFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"
                AppLogger.shared.warn(
                    "Aborted UI send for \(desktopHost.displayName): user switched focus to \(actualFront)",
                    category: "reply"
                )
                return .copiedOnly(reason: T("窗口焦点已离开 \(desktopHost.displayName)，已复制回复，请手动粘贴", "\(desktopHost.displayName) lost focus. The reply is copied for you to paste."))
            }

            if let win = findPrimaryWindow(pid: pid) {
                if let expectedTitle = expectedAntigravityTitle,
                   let activeTitle = focuser.activeAntigravityConversationTitle(in: win),
                   !AntigravityConversationMatcher.titlesMatch(active: activeTitle, expected: expectedTitle) {
                    lastMismatchedAntigravityTitle = activeTitle
                    try? await Task.sleep(nanoseconds: 140_000_000)
                    continue
                }
                lastMismatchedAntigravityTitle = nil
                let (found, stats) = findChatInputElement(in: win, host: desktopHost)
                lastScanStats = stats
                if let found {
                    matchedInput = found
                    break
                }
            }
            try? await Task.sleep(nanoseconds: 140_000_000)
        }

        if let mismatchedTitle = lastMismatchedAntigravityTitle {
            copyToPasteboard(trimmed)
            AppLogger.shared.warn(
                "Aborted UI send for Antigravity: active conversation \"\(mismatchedTitle)\" does not match expected \"\(expectedAntigravityTitle ?? "")\"",
                category: "reply"
            )
            return .copiedAndFocused(
                appName: desktopHost.displayName,
                reason: T("未确认切到目标 Antigravity 会话，已复制回复，请 ⌘V 发送", "Could not confirm the target Antigravity conversation. The reply is copied. Paste it with ⌘V.")
            )
        }

        guard let input = matchedInput else {
            copyToPasteboard(trimmed)
            AppLogger.shared.warn(
                "Could not confidently locate chat composer in \(desktopHost.displayName) (visited=\(lastScanStats.visited) maxDepth=\(lastScanStats.maxDepthSeen) candidates=\(lastScanStats.textCandidates))",
                category: "reply"
            )
            return .copiedAndFocused(
                appName: desktopHost.displayName,
                reason: T("未定位到 \(desktopHost.displayName) 输入框，已复制回复，请 ⌘V 发送", "The \(desktopHost.displayName) text field was not found. The reply is copied. Paste it with ⌘V.")
            )
        }

        // 6. Focus the located chat composer and verify focus before touching keyboard
        let focused = await focusInputElement(input.element, frame: input.frame, expectedPID: pid)
        guard focused else {
            copyToPasteboard(trimmed)
            AppLogger.shared.warn("Could not focus chat composer in \(desktopHost.displayName)", category: "reply")
            return .copiedAndFocused(
                appName: desktopHost.displayName,
                reason: T("未能聚焦 \(desktopHost.displayName) 输入框，已复制回复，请 ⌘V 发送", "The \(desktopHost.displayName) text field could not be focused. The reply is copied. Paste it with ⌘V.")
            )
        }

        try? await Task.sleep(nanoseconds: 80_000_000)

        // Final frontmost check right before paste + Return
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            copyToPasteboard(trimmed)
            return .copiedOnly(reason: T("窗口焦点已切换，已复制回复，请手动粘贴", "Another window took focus. The reply is copied for you to paste."))
        }

        // 7. Paste with clipboard preservation, then press Return
        let pb = NSPasteboard.general
        let savedString = pb.string(forType: .string)
        pb.clearContents()
        pb.setString(trimmed, forType: .string)
        let pasteChangeCount = pb.changeCount

        postKeyCombo(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
        try? await Task.sleep(nanoseconds: 160_000_000)

        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            // Leave pasted text in clipboard so user doesn't lose it
            return .copiedOnly(reason: T("发送前焦点已离开 \(desktopHost.displayName)，已保留回复在剪贴板", "\(desktopHost.displayName) lost focus before sending. The reply is on the clipboard."))
        }

        postKeyCombo(keyCode: CGKeyCode(kVK_Return), flags: [])
        try? await Task.sleep(nanoseconds: 200_000_000)

        // Restore previous clipboard only if nothing else modified it
        if pb.changeCount == pasteChangeCount {
            pb.clearContents()
            if let savedString {
                pb.setString(savedString, forType: .string)
            }
        }

        AppLogger.shared.info("Delivered visible reply via UI to \(desktopHost.displayName)", category: "reply")
        return .sentViaUI(appName: desktopHost.displayName)
    }

    /// Selects an option (or submits a custom "Other" reply) inside Antigravity's native
    /// `ask_question` questionnaire widget via verified Accessibility controls.
    func answerAntigravityQuestion(
        optionText: String? = nil,
        customText: String? = nil,
        target: SessionFocuser.FocusTarget,
        focuser: SessionFocuser
    ) async -> ReplyDeliveryOutcome {
        let trimmedOption = optionText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCustom = customText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackText = trimmedCustom ?? trimmedOption ?? ""
        guard !fallbackText.isEmpty else {
            return .copiedOnly(reason: T("回复内容为空", "The reply is empty"))
        }

        // 1. Focus Antigravity and navigate to the exact conversation
        _ = focuser.focus(target: target)
        await focuser.awaitPendingNavigation()

        guard let hostApp = focuser.resolveTargetApplication(for: target),
              let bundleID = hostApp.bundleIdentifier,
              SupportedDesktopChatHost.detect(bundleID: bundleID) == .antigravity else {
            return .copiedOnly(reason: T("未找到 Antigravity 窗口，请打开原窗口作答", "Antigravity window not found. Answer in Antigravity."))
        }

        guard SessionFocuser.hasAccessibilityPermission else {
            return .copiedAndFocused(
                appName: "Antigravity",
                reason: T("未开启辅助功能权限，已切回 Antigravity，请直接点击原生选项", "Accessibility is off. Antigravity is open for you to pick the option.")
            )
        }

        let pid = hostApp.processIdentifier
        enableElectronAccessibility(pid: pid)

        guard await waitForFrontmost(app: hostApp, pid: pid, timeout: 1.2) else {
            return .copiedOnly(reason: T("未能切换到 Antigravity 前台，请在原窗口作答", "Could not bring Antigravity forward. Answer in Antigravity."))
        }

        try? await Task.sleep(nanoseconds: SupportedDesktopChatHost.antigravity.initialSwitchDelayNs)

        let expectedAntigravityTitle: String? = {
            guard let convID = SessionMetadataResolver.shared.extractAntigravityConversationID(
                sessionID: target.sessionID,
                transcriptPath: target.transcriptPath
            ) else { return nil }
            return SessionMetadataResolver.shared.resolveAntigravityConversation(conversationID: convID)?.title
        }()

        let deadline = Date().addingTimeInterval(2.4)
        var lastMismatchedTitle: String? = nil
        var triedExpand = false

        while Date() < deadline {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                return .copiedOnly(reason: T("窗口焦点已离开 Antigravity，请在原窗口作答", "Antigravity lost focus. Answer in Antigravity."))
            }

            if let win = findPrimaryWindow(pid: pid) {
                if let expectedTitle = expectedAntigravityTitle,
                   let activeTitle = focuser.activeAntigravityConversationTitle(in: win),
                   !AntigravityConversationMatcher.titlesMatch(active: activeTitle, expected: expectedTitle) {
                    lastMismatchedTitle = activeTitle
                    try? await Task.sleep(nanoseconds: 140_000_000)
                    continue
                }
                lastMismatchedTitle = nil

                if let questionnaire = findAntigravityQuestionnaire(in: win) {
                    if let option = trimmedOption, !option.isEmpty {
                        if let row = findAntigravityOptionRow(in: questionnaire.radioGroup, matching: option) {
                            var pressed = (AXUIElementPerformAction(row.element, kAXPressAction as CFString) == .success)
                            if !pressed, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                                postMouseClick(at: CGPoint(x: row.frame.midX, y: row.frame.midY))
                                pressed = true
                            }
                            guard pressed else {
                                return .copiedAndFocused(
                                    appName: "Antigravity",
                                    reason: T("未能点击 Antigravity 原生选项，请直接在原窗口选择", "Could not click the Antigravity option. Pick it directly in Antigravity.")
                                )
                            }

                            try? await Task.sleep(nanoseconds: 140_000_000)
                            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                               let freshWin = findPrimaryWindow(pid: pid),
                               let freshQ = findAntigravityQuestionnaire(in: freshWin),
                               let submitBtn = freshQ.submitButton,
                               copyAXBool(submitBtn, attribute: kAXEnabledAttribute) != false {
                                _ = AXUIElementPerformAction(submitBtn, kAXPressAction as CFString)
                                try? await Task.sleep(nanoseconds: 160_000_000)
                            }
                            AppLogger.shared.info("Selected native ask_question option in Antigravity", category: "reply")
                            return .sentViaUI(appName: "Antigravity")
                        }
                    } else if let custom = trimmedCustom, !custom.isEmpty {
                        if let otherInput = questionnaire.otherInput {
                            let focused = await focusInputElement(otherInput.element, frame: otherInput.frame, expectedPID: pid)
                            guard focused else {
                                copyToPasteboard(custom)
                                return .copiedAndFocused(
                                    appName: "Antigravity",
                                    reason: T("未能聚焦 Antigravity 提问输入框，已复制回复，请手动粘贴提交", "Could not focus the Antigravity question field. The reply is copied.")
                                )
                            }
                            try? await Task.sleep(nanoseconds: 80_000_000)
                            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                                copyToPasteboard(custom)
                                return .copiedOnly(reason: T("窗口焦点已离开 Antigravity，已复制回复", "Antigravity lost focus. The reply is copied."))
                            }
                            let pb = NSPasteboard.general
                            let savedString = pb.string(forType: .string)
                            pb.clearContents()
                            pb.setString(custom, forType: .string)
                            let pasteChangeCount = pb.changeCount

                            postKeyCombo(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
                            try? await Task.sleep(nanoseconds: 160_000_000)

                            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                                return .copiedOnly(reason: T("提交前焦点已离开 Antigravity，已保留回复在剪贴板", "Antigravity lost focus before submitting. The reply is on the clipboard."))
                            }

                            if let freshWin = findPrimaryWindow(pid: pid),
                               let freshQ = findAntigravityQuestionnaire(in: freshWin),
                               let submitBtn = freshQ.submitButton,
                               copyAXBool(submitBtn, attribute: kAXEnabledAttribute) != false {
                                _ = AXUIElementPerformAction(submitBtn, kAXPressAction as CFString)
                            } else {
                                postKeyCombo(keyCode: CGKeyCode(kVK_Return), flags: [])
                            }
                            try? await Task.sleep(nanoseconds: 200_000_000)

                            if pb.changeCount == pasteChangeCount {
                                pb.clearContents()
                                if let savedString {
                                    pb.setString(savedString, forType: .string)
                                }
                            }
                            AppLogger.shared.info("Submitted custom ask_question reply in Antigravity", category: "reply")
                            return .sentViaUI(appName: "Antigravity")
                        }
                    }
                } else if !triedExpand, let expandBtn = findAntigravityExpandQuestionnaireButton(in: win) {
                    triedExpand = true
                    _ = AXUIElementPerformAction(expandBtn, kAXPressAction as CFString)
                    try? await Task.sleep(nanoseconds: 140_000_000)
                    continue
                }
            }
            try? await Task.sleep(nanoseconds: 140_000_000)
        }

        if let mismatchedTitle = lastMismatchedTitle {
            AppLogger.shared.warn(
                "Aborted native question selection in Antigravity: active \"\(mismatchedTitle)\" != expected \"\(expectedAntigravityTitle ?? "")\"",
                category: "reply"
            )
            return .copiedAndFocused(
                appName: "Antigravity",
                reason: T("未确认切到目标 Antigravity 会话，请在原窗口手动选择", "Could not confirm the target Antigravity conversation. Choose it directly in Antigravity.")
            )
        }

        if let custom = trimmedCustom, !custom.isEmpty {
            copyToPasteboard(custom)
            return .copiedAndFocused(
                appName: "Antigravity",
                reason: T("未找到 Antigravity 原生提问框（可能已作答或关闭），已复制内容", "Antigravity question prompt not found (it may already be answered). The text is copied.")
            )
        }
        return .copiedAndFocused(
            appName: "Antigravity",
            reason: T("未找到对应的 Antigravity 原生选项（可能已作答或关闭），请在原窗口核对", "The Antigravity native option was not found (it may already be answered). Check in Antigravity.")
        )
    }

    // MARK: - tmux Delivery

    private func sendViaTmux(text: String, pane: String) -> Bool {
        // Use a dedicated named buffer + bracketed paste (-p) so multi-line & CJK text
        // never triggers premature newlines or shell escaping issues.
        let bufferName = "agentpulse-\(UUID().uuidString.prefix(8))"
        let loaded = runCommand("/usr/bin/env", args: ["tmux", "load-buffer", "-b", bufferName, "-"], stdin: text)
        if loaded {
            let pasted = runCommand("/usr/bin/env", args: ["tmux", "paste-buffer", "-p", "-d", "-b", bufferName, "-t", pane])
            if pasted {
                usleep(80_000)
                return runCommand("/usr/bin/env", args: ["tmux", "send-keys", "-t", pane, "Enter"])
            }
            _ = runCommand("/usr/bin/env", args: ["tmux", "delete-buffer", "-b", bufferName])
        }

        // Fallback: literal single-line send-keys
        let singleLine = text.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        guard runCommand("/usr/bin/env", args: ["tmux", "send-keys", "-t", pane, "-l", "--", singleLine]) else {
            return false
        }
        usleep(60_000)
        return runCommand("/usr/bin/env", args: ["tmux", "send-keys", "-t", pane, "Enter"])
    }

    // MARK: - AX Chat Composer Discovery & Focus

    private struct AXScanStats {
        var visited: Int = 0
        var maxDepthSeen: Int = 0
        var textCandidates: Int = 0
    }

    private func waitForFrontmost(app: NSRunningApplication, pid: Int32, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var reActivated = false
        while Date() < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                return true
            }
            if !reActivated && deadline.timeIntervalSinceNow < timeout - 0.25 {
                reActivated = true
                NSApp.yieldActivation(to: app)
                app.unhide()
                app.activate(options: [.activateAllWindows])
            }
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    private func enableElectronAccessibility(pid: Int32) {
        let appElem = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(appElem, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appElem, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }

    private func findPrimaryWindow(pid: Int32) -> AXUIElement? {
        let appElem = AXUIElementCreateApplication(pid)
        var focusedWinRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElem, kAXFocusedWindowAttribute as CFString, &focusedWinRef) == .success,
           let win = focusedWinRef, CFGetTypeID(win) == AXUIElementGetTypeID() {
            return (win as! AXUIElement)
        }
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement], !windows.isEmpty else {
            return nil
        }
        return windows.max { a, b in
            let fa = copyAXFrame(a) ?? .zero
            let fb = copyAXFrame(b) ?? .zero
            return (fa.width * fa.height) < (fb.width * fb.height)
        }
    }

    private func findChatInputElement(
        in window: AXUIElement,
        host: SupportedDesktopChatHost
    ) -> ((element: AXUIElement, frame: CGRect)?, AXScanStats) {
        var stats = AXScanStats()
        guard let winFrame = copyAXFrame(window), winFrame.width > 0, winFrame.height > 0 else {
            return (nil, stats)
        }

        // Electron/Chromium chat composers sit deep in the AX hierarchy:
        // Claude Desktop ~26, Codex Desktop ~32, Antigravity ~35, Paseo ~65.
        var best: (element: AXUIElement, frame: CGRect, score: Int)? = nil
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var head = 0
        let maxVisited = 12_000
        let maxDepth = 96

        while head < queue.count && stats.visited < maxVisited {
            let (elem, depth) = queue[head]
            head += 1
            stats.visited += 1
            if depth > stats.maxDepthSeen { stats.maxDepthSeen = depth }

            let role = copyAXString(elem, attribute: kAXRoleAttribute) ?? ""
            if role == "AXTextArea" || role == "AXTextField" {
                stats.textCandidates += 1
                if let frame = copyAXFrame(elem) {
                    let meta = ChatInputCandidateMetadata(
                        role: role,
                        subrole: copyAXString(elem, attribute: kAXSubroleAttribute) ?? "",
                        title: copyAXString(elem, attribute: kAXTitleAttribute) ?? "",
                        description: copyAXString(elem, attribute: kAXDescriptionAttribute) ?? "",
                        placeholder: copyAXString(elem, attribute: kAXPlaceholderValueAttribute) ?? "",
                        frame: frame,
                        isEnabled: copyAXBool(elem, attribute: kAXEnabledAttribute) ?? true,
                        isFocused: copyAXBool(elem, attribute: kAXFocusedAttribute) ?? false
                    )
                    if let pts = ChatInputScorer.score(meta, inWindowFrame: winFrame, host: host) {
                        if best == nil || pts > best!.score {
                            best = (elem, frame, pts)
                        }
                    }
                }
            }

            if depth < maxDepth {
                for child in copyAXChildren(elem) {
                    queue.append((child, depth + 1))
                }
            }
        }

        return (best.map { ($0.element, $0.frame) }, stats)
    }

    private func focusInputElement(_ element: AXUIElement, frame: CGRect, expectedPID: Int32) async -> Bool {
        // 1. Direct AX focus
        _ = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        try? await Task.sleep(nanoseconds: 40_000_000)
        if isElementOrDescendantFocused(element, pid: expectedPID) {
            return true
        }

        // 2. AXPress on the input
        _ = AXUIElementPerformAction(element, kAXPressAction as CFString)
        try? await Task.sleep(nanoseconds: 60_000_000)
        if isElementOrDescendantFocused(element, pid: expectedPID) {
            return true
        }

        // 3. Synthetic click inside the input box (only while expected app is frontmost)
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == expectedPID else {
            return false
        }
        let clickPoint = CGPoint(x: frame.midX, y: frame.midY)
        postMouseClick(at: clickPoint)
        for _ in 0..<3 {
            try? await Task.sleep(nanoseconds: 60_000_000)
            if isElementOrDescendantFocused(element, pid: expectedPID) {
                return true
            }
        }
        return false
    }

    private func isElementOrDescendantFocused(_ element: AXUIElement, pid: Int32) -> Bool {
        if copyAXBool(element, attribute: kAXFocusedAttribute) == true {
            return true
        }
        let appElem = AXUIElementCreateApplication(pid)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef, CFGetTypeID(focused) == AXUIElementGetTypeID() else {
            return false
        }
        var current: AXUIElement? = (focused as! AXUIElement)
        for _ in 0..<8 {
            guard let cur = current else { break }
            if CFEqual(cur, element) { return true }
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(cur, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parent = parentRef, CFGetTypeID(parent) == AXUIElementGetTypeID() else {
                break
            }
            current = (parent as! AXUIElement)
        }
        return false
    }

    // MARK: - Antigravity Native Questionnaire AX Helpers

    private struct AntigravityQuestionnaireAX {
        let radioGroup: AXUIElement
        let radioGroupFrame: CGRect
        let submitButton: AXUIElement?
        let otherInput: (element: AXUIElement, frame: CGRect)?
    }

    private func findAntigravityQuestionnaire(in window: AXUIElement) -> AntigravityQuestionnaireAX? {
        guard let winFrame = copyAXFrame(window), winFrame.width > 0, winFrame.height > 0 else {
            return nil
        }

        var radioGroup: (element: AXUIElement, frame: CGRect)? = nil
        var submitCandidates: [(element: AXUIElement, frame: CGRect)] = []
        var textCandidates: [(element: AXUIElement, frame: CGRect, desc: String)] = []

        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var head = 0
        var visited = 0
        let maxVisited = 12_000
        let maxDepth = 64

        while head < queue.count && visited < maxVisited {
            let (elem, depth) = queue[head]
            head += 1
            visited += 1

            let role = copyAXString(elem, attribute: kAXRoleAttribute) ?? ""
            if role == "AXRadioGroup", let f = copyAXFrame(elem),
               f.width >= 160, f.height >= 24, f.minX > winFrame.minX + 220 {
                // Prefer the bottom-most radio group inside the chat pane (the active questionnaire)
                if radioGroup == nil || f.midY > radioGroup!.frame.midY {
                    radioGroup = (elem, f)
                }
            } else if role == "AXButton", let f = copyAXFrame(elem),
                      f.minX > winFrame.minX + 220, f.height > 0 {
                let title = copyAXString(elem, attribute: kAXTitleAttribute) ?? ""
                let desc = copyAXString(elem, attribute: kAXDescriptionAttribute) ?? ""
                if AntigravityQuestionMatcher.isSubmitButton(title: title, description: desc) {
                    submitCandidates.append((elem, f))
                }
            } else if role == "AXTextArea" || role == "AXTextField",
                      let f = copyAXFrame(elem), f.width >= 100, f.height >= 14, f.minX > winFrame.minX + 220 {
                let desc = copyAXString(elem, attribute: kAXDescriptionAttribute) ?? ""
                if !desc.lowercased().contains("message input") {
                    textCandidates.append((elem, f, desc))
                }
            }

            if depth < maxDepth {
                for child in copyAXChildren(elem) {
                    queue.append((child, depth + 1))
                }
            }
        }

        guard let rg = radioGroup else { return nil }

        let rgFrame = rg.frame
        let submit = submitCandidates.first { cand in
            cand.frame.minY >= rgFrame.minY - 12 && cand.frame.maxY <= rgFrame.maxY + 80
        }?.element

        let otherInput = textCandidates.first { cand in
            cand.frame.minY >= rgFrame.minY - 8 && cand.frame.maxY <= rgFrame.maxY + 48
        }.map { ($0.element, $0.frame) }

        return AntigravityQuestionnaireAX(
            radioGroup: rg.element,
            radioGroupFrame: rgFrame,
            submitButton: submit,
            otherInput: otherInput
        )
    }

    private func findAntigravityExpandQuestionnaireButton(in window: AXUIElement) -> AXUIElement? {
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var head = 0
        var visited = 0
        while head < queue.count && visited < 6000 {
            let (elem, depth) = queue[head]
            head += 1
            visited += 1
            let role = copyAXString(elem, attribute: kAXRoleAttribute) ?? ""
            if role == "AXButton" {
                let desc = (copyAXString(elem, attribute: kAXDescriptionAttribute) ?? "").lowercased()
                let title = (copyAXString(elem, attribute: kAXTitleAttribute) ?? "").lowercased()
                if desc.contains("expand questionnaire") || title.contains("expand questionnaire") {
                    return elem
                }
            }
            if depth < 48 {
                for child in copyAXChildren(elem) {
                    queue.append((child, depth + 1))
                }
            }
        }
        return nil
    }

    private func findAntigravityOptionRow(
        in radioGroup: AXUIElement,
        matching targetOption: String
    ) -> (element: AXUIElement, frame: CGRect)? {
        var queue: [(AXUIElement, Int)] = [(radioGroup, 0)]
        var head = 0
        var visited = 0

        while head < queue.count && visited < 1200 {
            let (elem, depth) = queue[head]
            head += 1
            visited += 1

            let role = copyAXString(elem, attribute: kAXRoleAttribute) ?? ""
            let val = role == "AXStaticText" ? (copyAXString(elem, attribute: kAXValueAttribute) ?? "") : ""
            let title = copyAXString(elem, attribute: kAXTitleAttribute) ?? ""
            let desc = copyAXString(elem, attribute: kAXDescriptionAttribute) ?? ""

            let matched = [val, title, desc].contains { text in
                !text.isEmpty && AntigravityQuestionMatcher.optionMatches(candidate: text, target: targetOption)
            }
            if matched {
                var current: AXUIElement? = elem
                for _ in 0..<5 {
                    guard let cur = current else { break }
                    if CFEqual(cur, radioGroup) { break }
                    if copyAXActions(cur).contains(kAXPressAction as String),
                       let frame = copyAXFrame(cur), frame.width > 20, frame.height > 10 {
                        return (cur, frame)
                    }
                    var parentRef: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(cur, kAXParentAttribute as CFString, &parentRef) == .success,
                          let parent = parentRef, CFGetTypeID(parent) == AXUIElementGetTypeID() else {
                        break
                    }
                    current = (parent as! AXUIElement)
                }
                if let frame = copyAXFrame(elem), frame.width > 20, frame.height > 10 {
                    return (elem, frame)
                }
            }

            if depth < 12 {
                for child in copyAXChildren(elem) {
                    queue.append((child, depth + 1))
                }
            }
        }
        return nil
    }

    private func copyAXActions(_ element: AXUIElement) -> [String] {
        var namesRef: CFArray?
        guard AXUIElementCopyActionNames(element, &namesRef) == .success,
              let names = namesRef as? [String] else {
            return []
        }
        return names
    }

    // MARK: - Low-level Input & AX Helpers

    private func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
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

    private func postMouseClick(at point: CGPoint) {
        guard let src = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) else {
            return
        }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private func copyAXString(_ element: AXUIElement, attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private func copyAXBool(_ element: AXUIElement, attribute: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? Bool
    }

    private func copyAXChildren(_ element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
              let list = value as? [AXUIElement] else {
            return []
        }
        return list
    }

    private func copyAXFrame(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        AXValueGetValue(posVal as! AXValue, .cgPoint, &pt)
        AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    private func runCommand(_ executable: String, args: [String], stdin: String? = nil) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        var inPipe: Pipe? = nil
        if stdin != nil {
            inPipe = Pipe()
            process.standardInput = inPipe
        }

        do {
            try process.run()
        } catch {
            return false
        }

        if let stdin, let inPipe {
            inPipe.fileHandleForWriting.write(Data(stdin.utf8))
            try? inPipe.fileHandleForWriting.close()
        }

        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}

/// Pure, testable matching helpers for Antigravity's native `ask_question` options & buttons.
enum AntigravityQuestionMatcher {
    static func isRecommended(_ raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasPrefix("(recommended)") || lower.hasPrefix("（推荐）") || lower.hasPrefix("(推荐)")
    }

    static func stripRecommendedPrefix(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["(Recommended)", "(recommended)", "（推荐）", "(推荐)"] {
            if trimmed.hasPrefix(prefix) {
                return String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return trimmed
    }

    static func optionMatches(candidate: String, target: String) -> Bool {
        let a = normalize(candidate)
        let b = normalize(target)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        let aStripped = normalize(stripRecommendedPrefix(candidate))
        let bStripped = normalize(stripRecommendedPrefix(target))
        return !aStripped.isEmpty && aStripped == bStripped
    }

    static func isSubmitButton(title: String, description: String) -> Bool {
        for raw in [title, description] {
            let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if norm == "submit" || norm.hasPrefix("submit ") || norm.hasPrefix("submit↵") || norm == "提交" {
                return true
            }
        }
        return false
    }

    private static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .lowercased()
    }
}
