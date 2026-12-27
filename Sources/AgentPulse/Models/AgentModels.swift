import Foundation
import SwiftUI

enum AgentKind: String, Codable, CaseIterable, Identifiable {
    case claude
    case codex
    case agy

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .agy: return "AGY"
        }
    }

    var mark: AgentMark {
        switch self {
        case .claude: return .claude
        case .codex:  return .codex
        case .agy:    return .agy
        }
    }

    var accentColor: Color {
        switch self {
        case .claude: return Nocturne.claude
        case .codex:  return Nocturne.codex
        case .agy:    return Nocturne.agy
        }
    }
}

enum AgentStatus: String, Codable, Equatable {
    case thinking   // Model reasoning / invocation active
    case tool       // Running a specific tool/command
    case waiting    // Waiting for user approval or input
    case done       // Turn finished recently
    case idle       // Running process or session, currently quiet
    case error      // Last tool or turn failed

    var label: String {
        switch self {
        case .thinking: return "THINKING"
        case .tool:     return "EXEC"
        case .waiting:  return "INPUT REQ"
        case .done:     return "DONE"
        case .idle:     return "IDLE"
        case .error:    return "ERROR"
        }
    }

    /// Human-facing label for the UI.
    var displayLabel: String {
        switch self {
        case .thinking: return T("思考中", "Thinking")
        case .tool:     return T("执行中", "Running")
        case .waiting:  return T("待确认", "Waiting")
        case .done:     return T("已完成", "Done")
        case .idle:     return T("空闲", "Idle")
        case .error:    return T("出错", "Error")
        }
    }

    var isActive: Bool {
        self == .thinking || self == .tool
    }

    var needsAttention: Bool {
        self == .waiting || self == .error
    }

    var sortRank: Int {
        switch self {
        case .waiting:           return 0
        case .tool, .thinking:   return 1
        case .error:             return 2
        case .done:              return 3
        case .idle:              return 4
        }
    }

    var color: Color {
        switch self {
        case .thinking: return Color(red: 0.25, green: 0.84, blue: 1.00) // Cyan
        case .tool:     return Color(red: 0.35, green: 0.90, blue: 0.82) // Teal-cyan
        case .waiting:  return Color(red: 1.00, green: 0.72, blue: 0.18) // Amber warning
        case .done:     return Color(red: 0.20, green: 0.88, blue: 0.55) // Emerald
        case .error:    return Color(red: 1.00, green: 0.32, blue: 0.40) // Crimson
        case .idle:     return Color(red: 0.48, green: 0.54, blue: 0.62) // Slate
        }
    }
}

enum TelemetrySource: String, Codable {
    case hook
    case scan
    case demo

    var badgeText: String {
        switch self {
        case .hook: return "HOOK"
        case .scan: return "SCAN"
        case .demo: return "DEMO"
        }
    }
}

struct NativePromptQuestion: Codable, Equatable, Sendable {
    let question: String
    let options: [String]
    let isMultiSelect: Bool
}

struct AgentSession: Identifiable, Codable, Equatable {
    let id: String
    let agent: AgentKind
    var status: AgentStatus
    var source: TelemetrySource
    var cwd: String?
    var projectName: String
    var summary: String?
    var currentTool: String?
    var toolDetail: String?
    var questionExcerpt: String? = nil
    var nativeQuestions: [NativePromptQuestion]? = nil
    var modelName: String?
    var pid: Int32?
    var startedAt: Date
    var updatedAt: Date
    var lastEvent: String?
    var errorMessage: String?
    var transcriptPath: String? = nil
    var liveActivityText: String? = nil
    var tty: String? = nil
    var hostApp: String? = nil
    var tmuxPane: String? = nil

    var displaySubtitle: String {
        if let error = errorMessage, status == .error, !error.isEmpty {
            return error
        }
        if status == .tool, let tool = currentTool, !tool.isEmpty {
            if let detail = toolDetail, !detail.isEmpty {
                return "\(tool) · \(detail)"
            }
            return tool
        }
        if status == .waiting {
            if let detail = toolDetail, !detail.isEmpty {
                return detail
            }
            return "Waiting for confirmation or input"
        }
        if status == .thinking,
           let live = liveActivityText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !live.isEmpty {
            return live
        }
        if let summary = summary, !summary.isEmpty {
            return summary
        }
        if let tool = currentTool, !tool.isEmpty {
            return "Last: \(tool)"
        }
        return cwd ?? "Active session"
    }

    func formattedElapsed(now: Date) -> String {
        let base = status.isActive || status == .waiting ? startedAt : updatedAt
        return Self.formattedElapsed(since: base, now: now)
    }

    static func formattedElapsed(since base: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(base)))
        if seconds < 60 {
            return String(format: "00:%02d", seconds)
        } else if seconds < 3600 {
            return String(format: "%02d:%02d", seconds / 60, seconds % 60)
        } else {
            return String(format: "%dh%02dm", seconds / 3600, (seconds % 3600) / 60)
        }
    }
}

/// JSON file payload written atomically by hook-report.py into ~/.agent-pulse/sessions/<key>.json
struct HookSessionPayload: Codable {
    let id: String
    let agent: String
    let status: String
    let event: String?
    let cwd: String?
    let projectName: String?
    let summary: String?
    let tool: String?
    let toolDetail: String?
    var questionExcerpt: String? = nil
    var nativeQuestions: [NativePromptQuestion]? = nil
    let model: String?
    let pid: Int32?
    let error: String?
    let transcriptPath: String?
    let tty: String?
    let hostApp: String?
    let tmuxPane: String?
    let startedAt: Double?
    let updatedAt: Double
    var lastUserPrompt: String? = nil

    /// Prefix host apps put on hidden helper turns (ChatGPT/Codex "suggested next message").
    /// Mirrors `APP_GENERATED_PROMPT_PREFIX` in hook-report.py.
    static let appGeneratedPromptPrefix = "This is an app-generated request"

    /// Hidden host-app turns, not user work. They never send Stop, so they must not count as running.
    var isAppGenerated: Bool {
        [lastUserPrompt, summary].contains { text in
            text?.drop(while: \.isWhitespace).hasPrefix(Self.appGeneratedPromptPrefix) == true
        }
    }
}
