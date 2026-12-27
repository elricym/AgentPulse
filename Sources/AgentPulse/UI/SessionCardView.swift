import AppKit
import SwiftUI

struct SessionCardView: View {
    let session: AgentSession
    let now: Date
    var compact: Bool = false
    var onSelect: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil
    var onOpenFolder: (() -> Void)? = nil
    var onCopyPath: (() -> Void)? = nil

    @State private var isHovered = false

    /// The padding sits inside the button, so the whole card can be pressed.
    private var ground: SurfaceRole {
        switch session.status {
        case .waiting: return .tinted(Nocturne.caution)
        case .error: return .tinted(Nocturne.alert)
        case .tool, .thinking, .done, .idle: return .card
        }
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Button {
                onSelect?()
            } label: {
                VStack(alignment: .leading, spacing: compact ? Space.xs : Space.s) {
                    // Top row: Agent badge + Project name + Elapsed time + Status pill
                    HStack(spacing: Space.xs) {
                        AgentTagBadge(agent: session.agent, compact: compact)

                        Text(session.cwd.map(ProjectNaming.name(forPath:)) ?? ProjectNaming.displayName(session.projectName))
                            .type(compact ? .label : .small, .semibold)
                            .foregroundColor(Nocturne.title)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Spacer(minLength: Space.xs)

                        Text(session.formattedElapsed(now: now))
                            .type(.caption, .medium)
                            .monospacedDigit()
                            .foregroundColor(session.status.isActive || session.status == .waiting ? session.status.color : Nocturne.faint)

                        StatusPillBadge(status: session.status)

                        if compact && isHovered && onSelect != nil {
                            Image(systemName: "arrow.up.forward")
                                .type(.micro, .bold)
                                .foregroundColor(Nocturne.info)
                        }
                    }

                    // Middle row: Current tool / task summary
                    HStack(alignment: .center, spacing: Space.xs) {
                        if session.status == .tool, let tool = session.currentTool {
                            Text(tool)
                                .type(.caption, .semibold)
                                .foregroundColor(Nocturne.info)
                                .pill(.tinted(Nocturne.info), height: ControlSize.small)

                            Text(session.toolDetail ?? session.summary ?? T("执行中…", "Working…"))
                                .type(.caption, design: .monospaced)
                                .foregroundColor(Nocturne.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        } else {
                            Text(MarkdownInlineRenderer.attributedString(
                                session.displaySubtitle,
                                fontSize: compact ? TypeSize.caption.rawValue : TypeSize.label.rawValue,
                                baseColor: session.status == .waiting ? Nocturne.caution.opacity(0.95) : Nocturne.secondary,
                                boldColor: session.status == .waiting ? Nocturne.caution : Nocturne.title,
                                allowLinks: false
                            ))
                                .lineLimit(compact ? 1 : 2)
                                .truncationMode(.tail)
                        }
                        Spacer(minLength: 0)
                    }

                    // Footer metadata (only in popover mode)
                    if !compact {
                        HStack(spacing: Space.s) {
                            Text(session.source.badgeText)
                                .type(.micro, .semibold)
                                .foregroundColor(session.source == .hook ? Nocturne.settled : Nocturne.faint)
                                .pill(.raised, height: ControlSize.small)

                            if let model = session.modelName, !model.isEmpty {
                                Text(model)
                                    .type(.micro, design: .monospaced)
                                    .foregroundColor(Nocturne.faint)
                                    .lineLimit(1)
                            }

                            if let pid = session.pid {
                                Text("PID \(pid)")
                                    .type(.micro, design: .monospaced)
                                    .foregroundColor(Nocturne.faint)
                            }

                            Spacer(minLength: Space.unit * 15)
                        }
                    }
                }
                .padding(Space.m)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Secondary quick actions layered on top (avoids nested Button conflicts)
            if !compact && isHovered {
                HStack(spacing: Space.s) {
                    if onSelect != nil {
                        Button {
                            onSelect?()
                        } label: {
                            HStack(spacing: Space.xs) {
                                Text(T("打开", "Open"))
                                    .type(.caption, .semibold)
                                Image(systemName: "arrow.up.forward")
                                    .type(.micro, .bold)
                            }
                            .foregroundColor(Nocturne.info)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(Pressable(wide: true))
                    }
                    if session.cwd != nil, let onOpenFolder {
                        Button(action: onOpenFolder) {
                            Image(systemName: "folder")
                                .type(.caption)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(Pressable(wide: true))
                        .foregroundColor(Nocturne.secondary)
                        .help(T("在访达中打开项目文件夹", "Open project folder in Finder"))
                    }
                    if session.cwd != nil, let onCopyPath {
                        Button(action: onCopyPath) {
                            Image(systemName: "doc.on.doc")
                                .type(.micro)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(Pressable(wide: true))
                        .foregroundColor(Nocturne.secondary)
                        .help(T("复制工作目录", "Copy working directory"))
                    }
                    if let onDismiss {
                        Button(action: onDismiss) {
                            Image(systemName: "xmark")
                                .type(.micro, .semibold)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(Pressable(wide: true))
                        .foregroundColor(Nocturne.secondary)
                        .help(T("关闭卡片", "Dismiss card"))
                    }
                }
                .padding(.horizontal, Space.m)
                .padding(.bottom, Space.m)
            }
        }
        .surface(ground, inset: Space.none, hovered: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
        .pointingHandCursor(onSelect != nil)
    }
}
