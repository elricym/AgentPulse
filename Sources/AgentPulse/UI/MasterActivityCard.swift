import SwiftUI

struct MasterActivityCard: View {
    let agent: AgentKind
    let title: String
    let status: AgentStatus
    let detail: String
    let startedAt: Date
    let now: Date
    var cancel: (() -> Void)? = nil

    var body: some View {
        let accent = status == .waiting ? Nocturne.caution : Nocturne.info
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.xs) {
                AgentTagBadge(agent: agent, compact: true)
                Text(title)
                    .type(.caption, .semibold)
                    .foregroundColor(Nocturne.title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Text(AgentSession.formattedElapsed(since: startedAt, now: now))
                    .monospacedDigit()
                    .foregroundColor(Nocturne.secondary)
                    .fixedSize()
                StatusPillBadge(status: status)
                if let cancel {
                    Button(T("中止", "Stop"), action: cancel)
                        .buttonStyle(Pressable(wide: true))
                        .foregroundColor(Nocturne.alert)
                        .fixedSize()
                }
            }
            Text(MarkdownInlineRenderer.attributedString(
                detail, fontSize: TypeSize.micro.rawValue, baseColor: Nocturne.secondary,
                boldColor: Nocturne.title, codeColor: accent, allowLinks: false
            ))
            .lineLimit(status == .waiting ? 8 : 2)
        }
        .type(.micro, .medium)
        .surface(.tinted(accent))
    }
}
