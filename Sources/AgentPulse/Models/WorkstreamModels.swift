import Foundation
import SwiftUI

enum WorkstreamStatus: String, Codable, CaseIterable, Equatable {
    case needsYou    // Blocking human decision, approval, or error
    case active      // Agents actively pushing progress
    case readyReview // Work finished recently, awaiting user review
    case stalled     // Dirty repo / unfinished work idle too long
    case done        // Completed / archived by user

    var label: String {
        switch self {
        case .needsYou:    return T("需要你", "Needs you")
        case .active:      return T("进行中", "In progress")
        case .readyReview: return T("待验收", "To review")
        case .stalled:     return T("半成品", "Unfinished")
        case .done:        return T("已完成", "Done")
        }
    }

    var englishCode: String {
        switch self {
        case .needsYou:    return "NEEDS YOU"
        case .active:      return "ACTIVE"
        case .readyReview: return "REVIEW"
        case .stalled:     return "STALLED"
        case .done:        return "DONE"
        }
    }

    var sortRank: Int {
        switch self {
        case .needsYou:    return 0
        case .active:      return 1
        case .readyReview: return 2
        case .stalled:     return 3
        case .done:        return 4
        }
    }

    var color: Color {
        switch self {
        case .needsYou:    return Nocturne.caution
        case .active:      return Nocturne.info
        case .readyReview: return Nocturne.settled
        case .stalled:     return Nocturne.claude
        case .done:        return Nocturne.faint
        }
    }

    var iconName: String {
        switch self {
        case .needsYou:    return "exclamationmark.bubble.fill"
        case .active:      return "bolt.fill"
        case .readyReview: return "checkmark.seal.fill"
        case .stalled:     return "clock.badge.exclamationmark"
        case .done:        return "checkmark.circle"
        }
    }
}

struct GitSnapshot: Codable, Equatable {
    let repoRoot: String
    let repoName: String
    let branch: String
    let dirtyFileCount: Int
    let stagedCount: Int
    let unstagedCount: Int
    let untrackedCount: Int
    let lastCommitSubject: String?
    let inspectedAt: Date

    var isDirty: Bool {
        dirtyFileCount > 0
    }

    var shortBadge: String {
        if dirtyFileCount > 0 {
            return "\(branch) · \(dirtyFileCount) dirty"
        }
        return "\(branch) · clean"
    }
}

struct Workstream: Identifiable, Codable, Equatable {
    let id: String
    let projectKey: String
    var projectName: String
    var repoPath: String?
    var branch: String?
    var title: String
    var status: WorkstreamStatus
    var summary: String
    var nextAction: String?
    var recommendation: String?
    var attentionReason: String?
    var conflictWarning: String?
    var gitSnapshot: GitSnapshot?
    var sessionIDs: [String]
    var agents: [AgentKind]
    var createdAt: Date
    var updatedAt: Date
    var lastFoldedAt: Date?
    var isCustomTitle: Bool = false
    var isArchived: Bool = false
}

enum AttentionSeverity: String, Codable, Equatable {
    case decision  // Agent is blocked waiting for your approval / answer
    case error     // Agent turn or tool failed and stopped
    case conflict  // Multiple agents touching same repo/branch
    case review    // A meaningful turn finished and is ready for review
    case stalled   // Dirty unfinished workstream sitting idle

    var label: String {
        switch self {
        case .decision: return T("需要你确认", "Needs your answer")
        case .error:    return T("执行出错", "Failed")
        case .conflict: return T("并发冲突", "Conflict")
        case .review:   return T("已完成", "Done")
        case .stalled:  return T("半成品提醒", "Left unfinished")
        }
    }

    var color: Color {
        switch self {
        case .decision: return Nocturne.caution
        case .error:    return Nocturne.alert
        case .conflict: return Nocturne.alert
        case .review:   return Nocturne.settled
        case .stalled:  return Nocturne.claude
        }
    }

    /// Two-character label for the collapsed notch wing.
    var compactLabel: String {
        switch self {
        case .decision: return T("确认", "Confirm")
        case .error:    return T("出错", "Error")
        case .conflict: return T("冲突", "Conflict")
        case .review:   return T("完成", "Done")
        case .stalled:  return T("闲置", "Stalled")
        }
    }

    var symbol: String {
        switch self {
        case .decision: return "hand.raised.fill"
        case .error:    return "exclamationmark.triangle.fill"
        case .conflict: return "arrow.triangle.merge"
        case .review:   return "checkmark"
        case .stalled:  return "clock"
        }
    }

    var priority: Int {
        switch self {
        case .decision: return 0
        case .error:    return 1
        case .conflict: return 2
        case .review:   return 3
        case .stalled:  return 4
        }
    }

    /// Blocking items stay visible in the compact notch wings until resolved and are the only
    /// severities allowed to auto-pop the island. Informational ones stay quiet on the board.
    var isBlocking: Bool {
        self == .decision || self == .error || self == .conflict
    }

    var shouldAutoPop: Bool {
        isBlocking
    }

    // MARK: Pop-up timing policy

    /// How long a signal must hold steady before the island pops. Filters out
    /// permission prompts that get answered quickly and brief tool/conflict flickers.
    var settleDelay: TimeInterval {
        switch self {
        case .decision: return 2.5
        case .error:    return 5.0
        case .conflict: return 15.0
        case .review:   return 0.8
        case .stalled:  return 2.0
        }
    }

    /// Minimum time before the same item ID can auto-pop again after flickering away and back.
    var rePopCooldown: TimeInterval {
        switch self {
        case .decision: return 30
        case .error:    return 180
        case .conflict: return 600
        case .review:   return 0
        case .stalled:  return 0
        }
    }

    var soundName: String? {
        switch self {
        case .decision: return "Funk"
        case .error:    return "Basso"
        case .conflict: return "Basso"
        case .review:   return nil
        case .stalled:  return nil
        }
    }
}

struct MasterAttentionItem: Identifiable, Equatable {
    /// Stable per-episode fingerprint: one waiting prompt, one finished turn, one conflict.
    /// It must not drift while the episode lasts, or the island re-pops the same thing.
    let id: String
    let workstreamID: String
    let projectName: String
    let title: String
    let reason: String
    let recommendation: String?
    let severity: AttentionSeverity
    let primarySessionID: String?
    let createdAt: Date
    /// Original event timestamp (e.g. when `Stop` fired), preserved when Master replaces a provisional card.
    var eventCreatedAt: Date? = nil
    var agent: AgentKind? = nil
    var hostApp: String? = nil
    /// Inferred by the AI fold rather than observed from a live session; never auto-pops.
    var isAdvisory: Bool = false
    /// Linked decision card ID & direct action options rendered inside the Notch Island peek.
    var cardID: String? = nil
    var options: [MasterActionOption] = []
    var liveGateActive: Bool = false
    /// True when user replies deliver as visible chat messages (tmux / AX UI) rather than requiring
    /// a parked Stop hook gate.
    var directReplyViaVisibleChat: Bool = false
    /// Provisional item shown the moment a Stop/Error event fires, while the Master brain is still
    /// thinking. It pops immediately and is swapped in place for the Master's card once ready.
    var isAwaitingMaster: Bool = false
    /// The turn ended without a clear question, so only Master can tell whether it needs the user.
    /// Such an item shows in the popup alone: it makes no sound and does not count as a decision yet.
    var isTentative: Bool = false
    /// Master found nothing to decide while the user was still using the popup. It can still take a reply.
    var isSettled: Bool = false
    /// True when this attention item represents an interactive host-native question (e.g. AGY `ask_question`)
    /// whose options are directly selectable via the host's native questionnaire UI.
    var isNativeQuestion: Bool = false
    /// ID of the provisional item this card replaces, so the open peek updates in place
    /// instead of folding and re-popping.
    var evidence: String? = nil
    var evidenceOrigin: String? = nil
    var masterAdvice: String? = nil
    var supersedesID: String? = nil
    var transcriptPath: String? = nil

    /// Whether clicking a reply option can deliver directly without requiring manual paste.
    var canDirectReply: Bool { liveGateActive || directReplyViaVisibleChat || isNativeQuestion }

    /// The peek shows a reply box when a typed answer has somewhere to go: a decision card, a
    /// live gate still waiting on the Master, or a native Antigravity questionnaire's "Other" box.
    var acceptsReply: Bool { cardID != nil || isAwaitingMaster || isSettled || isNativeQuestion }

    var badge: (label: String, severity: AttentionSeverity) {
        if isSettled { return (AttentionSeverity.review.compactLabel, .review) }
        if isTentative { return (T("刚停下", "Stopped"), .review) }
        return (severity.compactLabel, severity)
    }
}

enum MasterBrainBackend: String, Codable, CaseIterable, Identifiable {
    case agy
    case claude
    case codex

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .agy:    return "Antigravity (agy)"
        case .claude: return "Claude Code (claude)"
        case .codex:  return "Codex CLI (codex)"
        }
    }

    var shortLabel: String {
        switch self {
        case .agy:    return "AGY"
        case .claude: return "CLD"
        case .codex:  return "CDX"
        }
    }

    /// Can work on a copy of a conversation and drop it. Antigravity has no such option.
    var canBranch: Bool { self != .agy }
}

struct MasterModelOption: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let displayName: String
}

/// 5-step Master autonomy slider (L0 ~ L4).
enum MasterAutonomyLevel: Int, Codable, CaseIterable, Identifiable, Comparable {
    case advisor = 0     // L0: Pure advisor, zero automatic action
    case silentSafe = 1  // L1: Quietly skip noise, show options for everything else
    case simpleTasks = 2 // L2: Default — auto-push routine test/lint/fix follow-ups
    case orchestrate = 3 // L3: Make routine technical picks + dispatch peer agents
    case fullAuto = 4    // L4: Full autonomy within hard L0 safety boundaries

    var id: Int { rawValue }

    static func < (lhs: MasterAutonomyLevel, rhs: MasterAutonomyLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var shortCode: String {
        "L\(rawValue)"
    }

    var displayName: String {
        switch self {
        case .advisor:     return T("纯参谋", "Advise only")
        case .silentSafe:  return T("静默放行", "Quiet pass")
        case .simpleTasks: return T("推进简单活", "Simple tasks")
        case .orchestrate: return T("主控调度", "Orchestrate")
        case .fullAuto:    return T("全权托管", "Full auto")
        }
    }

    var accentColor: Color {
        switch self {
        case .advisor:     return Nocturne.secondary
        case .silentSafe:  return Nocturne.info
        case .simpleTasks: return Nocturne.settled
        case .orchestrate: return Nocturne.caution
        case .fullAuto:    return Nocturne.claude
        }
    }

    var subtitle: String {
        switch self {
        case .advisor:     return T("只提炼卡点并给一键选项，零自动执行", "Points out blockers and offers choices. Never acts alone.")
        case .silentSafe:  return T("低风险静默不打扰，所有回复与选择给你出选项", "Stays quiet on low risk. Every reply and choice comes to you.")
        case .simpleTasks: return T("自动回复测试/lint/小报错收尾；方案取舍问你", "Finishes tests, lint and small errors alone. Asks about trade-offs.")
        case .orchestrate: return T("可按偏好自动回复常规技术选择，重大取舍问你", "Makes routine technical choices your way. Asks about big ones.")
        case .fullAuto:    return T("除安全红线外自动直接回复原会话推进，完成后汇报", "Replies and moves work along alone, within the safety limits, then reports.")
        }
    }

    static func fromLegacyMode(_ raw: String?) -> MasterAutonomyLevel {
        switch raw?.lowercased() {
        case "observe":   return .advisor
        case "shadow":    return .silentSafe
        case "autopilot": return .orchestrate
        default:          return .simpleTasks
        }
    }
}

// MARK: - Unified Master Decision Card & Direct Action Options

enum MasterActionKind: String, Codable, Equatable {
    case reply
    case dispatch
    case focus
    case dismiss
    case updatePolicy = "update_policy"
}

struct MasterActionOption: Identifiable, Codable, Equatable {
    let id: String
    let label: String
    let kind: MasterActionKind
    var isRecommended: Bool = false
    var requiredLevel: Int = 0
    var replyText: String? = nil
    var targetAgent: AgentKind? = nil
    var targetCWD: String? = nil
    var targetSessionID: String? = nil
    var taskTitle: String? = nil
    var policyDirective: String? = nil
    var policyPattern: String? = nil
    var rationale: String? = nil
    /// What happens after the click: whether files change, anything is committed or sent out.
    var effect: String? = nil

    // Presentation only. Never rewrite the payload sent to a provider.
    var displayAction: String {
        let title = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let generic = ["按推荐继续", "继续执行推荐方案", "直接回复原会话"]
        if kind == .reply, title.count <= 4 || title.hasSuffix("…") || generic.contains(title) {
            return instruction(fallback: title)
        }
        return title
    }

    func effectLabel(live: Bool) -> String {
        switch kind {
        case .reply: return live ? T("直接回复", "Reply") : T("复制并打开窗口", "Copy, open window")
        case .dispatch: return T("复制指令", "Copy text")
        case .focus: return T("打开窗口", "Open window")
        case .dismiss: return T("不发送回复", "Nothing sent")
        case .updatePolicy: return T("修改长期规则", "Change a rule")
        }
    }

    func supportingText(fallback: String) -> String {
        let outcome = effect?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if kind != .updatePolicy && !outcome.isEmpty && outcome != displayAction { return outcome }
        let basis = self.basis ?? ""

        if kind != .updatePolicy && !basis.isEmpty && basis != displayAction { return basis }
        switch kind {
        case .reply:
            let text = instruction(fallback: label)
            // The title already is the whole reply.
            return text == displayAction ? "" : text
        case .dispatch: return instruction(fallback: fallback)
        case .focus: return T("结束本次待确认，在原会话中查看上下文", "Closes this and shows the session")
        case .dismiss: return T("关闭这项待确认，不向原会话发送消息", "Closes this. Nothing is sent.")
        case .updatePolicy: return "[\(policyDirective ?? "?")] \(policyPattern ?? "缺少规则")"
        }
    }

    /// Why this option exists, when Master gave a reason.
    var basis: String? {
        let text = rationale?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty || text == "Master 未提供依据" ? nil : text
    }

    func instruction(fallback: String) -> String {
        let text = replyText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? fallback : text
    }
}

enum MasterCardState: String, Codable, Equatable {
    case pending
    case autoHandled = "auto_handled"
    case resolved
    case expired
}

struct MasterDecisionCard: Identifiable, Codable, Equatable {
    let id: String
    let createdAt: Date
    var updatedAt: Date
    var eventCreatedAt: Date? = nil
    /// Asks the user to confirm something Pulse wrote: a message for a session, or a rule. It waits until the user decides.
    var isPulseDraft: Bool? = nil
    var sessionID: String? = nil
    var workstreamID: String? = nil
    var agent: AgentKind? = nil
    var projectName: String
    /// "stop" | "question" | "error" | "dispatch_done" | "user" | "master_note" | "day_divider"
    var eventKind: String
    var headline: String
    var detail: String? = nil
    var state: MasterCardState
    var options: [MasterActionOption] = []
    var chosenOptionLabel: String? = nil
    var liveGateID: String? = nil
    var canRevert: Bool = false
    var activeJobID: String? = nil
    var hostApp: String? = nil
    var cwd: String? = nil
    /// Original session excerpt (reply / error / tool detail) persisted with the feed card so
    /// the Master feed can show and open the original text even after resolution or restart.
    var sourceExcerpt: String? = nil
    var transcriptPath: String? = nil
    /// The user's own request that led to this moment, as the host recorded it.
    var userPrompt: String? = nil
    /// Results from the conversation that the decision rests on.
    var facts: CardFacts? = nil
    /// Master's advice. `detail` can also hold a plain excerpt when no advice was given.
    var advice: String? = nil
}

extension MasterDecisionCard {
    /// The words the user confirms on a card Pulse wrote, to tell the same one from another.
    var written: String? {
        guard isPulseDraft == true, let yes = options.first(where: { $0.kind == .reply || $0.kind == .updatePolicy }) else { return nil }
        let words = yes.kind == .reply ? yes.replyText ?? "" : "[\(yes.policyDirective ?? "")] \(yes.policyPattern ?? "")"
        return words.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    /// The user let it through: it was sent, copied or saved.
    var wentThrough: Bool {
        let declined = options.filter { $0.kind == .dismiss }.map(\.label) + [WorkstreamEngine.Closing.ignored.rawValue, WorkstreamEngine.Closing.opened.rawValue]
        return state == .resolved && !declined.contains(chosenOptionLabel ?? "")
    }

    /// Cards sharing this key belong to the same session (falling back to workstream, then cwd)
    /// and fold into one entry in the Master tab. Master's own messages, user commands and
    /// day dividers have no key and never merge.
    var mergeKey: String? {
        // It belongs to no question. A session keeps its own open, in case the message is not sent.
        if isPulseDraft == true { return "draft:\(id)" }
        switch eventKind {
        case "user", "master_note", "day_divider":
            return nil
        default:
            break
        }
        if let sid = sessionID, !sid.isEmpty { return "session:\(sid)" }
        if let ws = workstreamID, !ws.isEmpty { return "workstream:\(ws)" }
        if let cwd, !cwd.isEmpty { return "cwd:\(cwd)" }
        return nil
    }
}

/// One row in the Master tab: the latest card of a session plus the older cards folded under it
/// (newest first).
struct MasterFeedEntry: Identifiable, Equatable {
    let card: MasterDecisionCard
    let folded: [MasterDecisionCard]
    var id: String { card.id }
}

// MARK: - Hook Gate & Control Plane Protocol

struct HookGateRequest: Codable {
    var hostApp: String? = nil
    let agent: String
    let event: String
    let sessionId: String
    let cwd: String?
    let projectName: String?
    let tool: String?
    let toolDetail: String?
    let summary: String?
    let transcriptPath: String?
    let error: String?
    let errorExcerpt: String?
    let replyExcerpt: String?
    let terminationReason: String?
    let fullyIdle: Bool?
    let lastAssistantMessage: String?
    let userPrompt: String?
    let questionJSON: String?
}

struct HookGateResponse: Codable {
    let action: String      // "noop" | "allow" | "deny" | "ask" | "continue"
    let reason: String?
    let ruleSource: String
    let shadowOnly: Bool
}

struct MasterActivityEntry: Identifiable, Codable, Equatable {
    let id: String
    let workstreamID: String?
    let kind: String      // "fold", "conflict", "attention", "done", "auto", "dispatch", "system"
    let message: String
    let createdAt: Date
}

struct MasterControlOptionInput: Codable {
    let label: String
    let kind: String
    let isRecommended: Bool?
    let requiredLevel: Int?
    let rationale: String?
    let replyText: String?
    let targetAgent: String?
    let targetCwd: String?
    let targetSessionId: String?
    let taskTitle: String?
    let policyDirective: String?
    let policyPattern: String?
    let effect: String?
}

struct MasterControlRequest: Codable {
    let kind: String          // "control"
    let token: String
    let command: String       // "get_state" | "handle_session_event" | "reply_session" | "spawn_task" | "focus_session" | "update_policy" | "update_workstream" | "save_memory"
    let workstreamId: String?
    let sessionId: String?
    let agent: String?
    let cwd: String?
    let title: String?
    let prompt: String?
    let directive: String?
    let pattern: String?
    let action: String?       // "mark_done" | "archive" | "escalate"
    let reason: String?
    let recommendation: String?
    let memoryNote: String?
    // handle_session_event fields
    let gateId: String?
    let decision: String?     // "silent_done" | "propose_or_auto"
    let headline: String?
    let detail: String?
    let recommendedIndex: Int?
    let options: [MasterControlOptionInput]?
    let factsTitle: String?
    let facts: [CardFacts.Row]?
    // find_sessions, read_session and get_state
    var query: String? = nil
    var project: String? = nil
    var status: String? = nil
    var before: Int? = nil
    var around: Int? = nil
    var include: [String]? = nil
    // reply_session and update_policy, when a message is answered again
    var replaces: String? = nil
}

struct MasterControlResponse: Codable {
    let ok: Bool
    let status: String        // "executed" | "pending_approval" | "denied" | "error"
    let message: String
    let approvalId: String?
    let payloadJSON: String?
}

struct DispatchedJob: Identifiable, Equatable {
    enum JobStatus: String, Equatable {
        case running
        case done
        case error
        case cancelled

        var label: String {
            switch self {
            case .running:   return T("执行中", "Running")
            case .done:      return T("已完成", "Done")
            case .error:     return T("失败", "Failed")
            case .cancelled: return T("已中止", "Stopped")
            }
        }

        var color: Color {
            switch self {
            case .running:   return Nocturne.info
            case .done:      return Nocturne.settled
            case .error:     return Nocturne.alert
            case .cancelled: return Nocturne.faint
            }
        }
    }

    let id: String
    let agent: AgentKind
    let isResume: Bool
    let workstreamID: String?
    let projectName: String
    let cwd: String
    let prompt: String
    var status: JobStatus
    var outputExcerpt: String?
    let startedAt: Date
    var finishedAt: Date?
    var pid: Int32?
}

extension MasterAttentionItem {
    /// Action options rendered as dynamic buttons in the peek popup.
    /// The footer always has a separate shortcut to the original window.
    var peekActionOptions: [MasterActionOption] {
        // Opening the window and leaving it alone have their own buttons on every card.
        let limit = isNativeQuestion ? 4 : 3
        return Array(options.filter { $0.kind != .focus && $0.kind != .dismiss }.prefix(limit))
    }

    var voiceTarget: String { "peek:\(supersedesID ?? id)" }

    var excerptHeight: CGFloat {
        let text = evidence ?? ""
        let newlines = text.filter { $0 == "\n" }.count
        if peekActionOptions.isEmpty, text.hasPrefix("原生提问\n") {
            return min(140, max(72, CGFloat(newlines + 1) * 20))
        }
        if text.count <= 72 && newlines <= 1 { return 48 }
        return isAwaitingMaster || isSettled || !peekActionOptions.isEmpty ? 64 : 56
    }

    static let evidenceInset = Space.s

    /// Total frame height of the evidence / option-preview box, with its inset.
    var evidenceHeight: CGFloat {
        excerptHeight + Self.evidenceInset * 2
    }

    func actionPreview(for option: MasterActionOption) -> String {
        switch option.kind {
        case .reply:
            let route: String
            if isNativeQuestion {
                route = T("将在 Antigravity 原生提问中点选提交", "Selects and submits in Antigravity's native prompt")
            } else if liveGateActive {
                route = T("将回复给原会话", "Replies to the session")
            } else if directReplyViaVisibleChat {
                route = T("将作为真实消息发送至原会话", "Sent to the session as a real message")
            } else {
                route = T("将复制以下内容并打开原窗口，请手动粘贴", "Copies this and opens the window for you to paste")
            }
            return "\(route)\n\(option.instruction(fallback: option.label))"
        case .dispatch:
            return "将复制以下指令，不会后台执行\n\(option.instruction(fallback: recommendation ?? reason))"
        case .focus, .dismiss, .updatePolicy:
            return explanation(for: option)
        }
    }

    func explanation(for option: MasterActionOption) -> String {
        let effect: String
        switch option.kind {
        case .reply:
            let route: String
            if liveGateActive {
                route = T("直接回注原会话", "Goes straight into the session")
            } else if directReplyViaVisibleChat {
                route = T("发送消息至原会话", "Sent to the session")
            } else {
                route = T("实时通道已过期，点击复制并切回原窗口", "The live channel has closed. Copies this and opens the window.")
            }
            let worker = option.targetAgent ?? agent ?? .claude
            let session = WorkerDispatcher.cleanSessionID(option.targetSessionID ?? primarySessionID, agent: worker)
            let target = "\(worker.displayName) · \(session ?? "未锁定会话")"
            effect = "\(route) · \(target)\n\(option.instruction(fallback: option.label))"
        case .dispatch:
            let agent = option.targetAgent ?? .codex
            effect = "后台派单已禁用（点击复制指令 · \(agent.displayName)）\n\(option.instruction(fallback: recommendation ?? reason))"
        case .focus:
            effect = isAwaitingMaster ? T("只跳转，Master 继续分析", "Opens the window") : T("跳转并结束待拍板，不发送消息", "Opens the window and closes this. Nothing is sent.")
        case .dismiss:
            effect = T("结束待拍板，不发送消息", "Closes this. Nothing is sent.")
        case .updatePolicy:
            effect = "写入 policy.md · [\(option.policyDirective ?? "?")] \(option.policyPattern ?? "缺少规则")"
        }
        let basis = option.rationale.map { "\n依据  \($0)" } ?? ""
        return "「\(option.label)」\(basis)\n\(effect)"
    }
}

/// Live sessions temporarily take the place of their timeline entry. A pending
/// decision always keeps its controls, even if telemetry hasn't caught up yet.
extension [MasterDecisionCard] {
    /// Cards saved at the same moment keep the later one first.
    func newestFirst() -> [MasterDecisionCard] {
        enumerated().sorted {
            ($0.element.createdAt, $0.offset) > ($1.element.createdAt, $1.offset)
        }.map(\.element)
    }
}

struct MasterActivityFeed {
    struct Activity: Identifiable {
        let session: AgentSession
        let history: [MasterDecisionCard]
        var id: String { "session:\(session.id)" }
    }

    var waiting: [Activity] = []
    var running: [Activity] = []
    var timeline: [MasterFeedEntry] = []

    init(sessions: [AgentSession], pending: [MasterFeedEntry], timeline: [MasterFeedEntry],
         isArchived: (AgentSession) -> Bool = { _ in false }) {
        var seen = Set(pending.compactMap { $0.card.mergeKey })
        let live = sessions.filter {
            ($0.status.isActive || $0.status == .waiting) && !isArchived($0) && seen.insert("session:\($0.id)").inserted
        }
        let keys = Set(live.map { "session:\($0.id)" })
        var history: [String: [MasterDecisionCard]] = [:]
        // The Inbox names each day itself, so saved day dividers are not rows.
        for entry in timeline where entry.card.eventKind != "day_divider" {
            if let key = entry.card.mergeKey, keys.contains(key) {
                history[key] = [entry.card] + entry.folded
            } else {
                self.timeline.append(entry)
            }
        }
        for session in live.sorted(by: { ($0.startedAt, $0.id) > ($1.startedAt, $1.id) }) {
            let activity = Activity(session: session, history: history["session:\(session.id)"] ?? [])
            if session.status == .waiting {
                waiting.append(activity)
            } else {
                running.append(activity)
            }
        }
    }

}

struct CardAnswer: Equatable, Identifiable {
    let id = UUID()
    let question: String
    /// Empty until Pulse has answered.
    var answer: String?
}
