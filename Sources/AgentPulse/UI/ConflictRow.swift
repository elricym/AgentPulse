import SwiftUI

/// Two agents are changing the same branch. It informs only: nothing is waiting for an answer here.
struct ConflictRow: View {
    let workstream: Workstream
    let sessions: [AgentSession]

    private var message: String {
        var names = [String]()
        for session in sessions where session.status.isActive && !names.contains(session.agent.displayName) {
            names.append(session.agent.displayName)
        }
        guard names.count > 1 else { return workstream.conflictWarning ?? "" }
        let agents = names.joined(separator: " + ")
        return T("\(agents) 正在同时修改这里", "\(agents) are changing this at the same time")
    }

    var body: some View {
        HStack(spacing: Space.s) {
            Image(systemName: AttentionSeverity.conflict.symbol).foregroundColor(Nocturne.alert)
            VStack(alignment: .leading, spacing: Space.xs) {
                Text([workstream.projectName, workstream.branch].compactMap { $0 }.joined(separator: " · "))
                    .type(.caption, .semibold).foregroundColor(Nocturne.title).lineLimit(1).truncationMode(.middle)
                Text(message).type(.micro, .medium).foregroundColor(Nocturne.secondary).lineLimit(2)
            }
            Spacer(minLength: Space.s)
            ActivityPill(label: AttentionSeverity.conflict.compactLabel, color: Nocturne.alert, highlighted: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .surface(.tinted(Nocturne.alert))
        .accessibilityElement(children: .combine)
    }
}
