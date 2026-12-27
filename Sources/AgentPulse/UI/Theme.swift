import AppKit
import SwiftUI

struct PulseBeacon: View {
    let color: Color
    let isPulsing: Bool
    var size = Space.xs

    var body: some View {
        ZStack {
            if isPulsing {
                Circle()
                    .fill(color.opacity(0.24))
                    .frame(width: size * 1.9, height: size * 1.9)
            }
            Circle()
                .fill(color)
                .frame(width: size, height: size)
                .shadow(color: isPulsing ? color.opacity(0.65) : .clear, radius: Space.xs)
        }
        .frame(width: size * 2.0, height: size * 2.0)
    }
}

struct AgentTagBadge: View {
    let agent: AgentKind
    var compact: Bool = false

    var body: some View {
        HStack(spacing: Space.xs) {
            AgentIcon(agent.mark, size: ControlSize.mark)
            Text(agent.displayName)
                .type(compact ? .micro : .caption, .semibold)
        }
        .foregroundColor(agent.accentColor)
        .pill(.tinted(agent.accentColor), height: ControlSize.small)
        .fixedSize()
    }
}

struct StatusPillBadge: View {
    let status: AgentStatus

    var body: some View {
        ActivityPill(label: status.displayLabel, color: status.color,
                     highlighted: status.isActive || status == .waiting)
    }
}

struct ActivityPill: View {
    let label: String
    let color: Color
    var highlighted = false

    var body: some View {
        HStack(spacing: Space.xs) {
            PulseBeacon(color: color, isPulsing: highlighted, size: Space.xs)
            Text(label)
                .type(.micro, .semibold)
                .foregroundColor(color)
        }
        .pill(.tinted(color), height: ControlSize.small)
        .fixedSize()
    }
}

struct VisualEffectBackdrop: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.appearance = NSAppearance(named: .darkAqua)
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

// Private SkyLight/CoreGraphics calls, linked through AppKit. Without "SetsCursorInBackground"
// the window server ignores cursor changes from an app that isn't frontmost, so the island
// (which never steals focus on hover) would always show the arrow.
@_silgen_name("_CGSDefaultConnection")
private func _CGSDefaultConnection() -> Int32

@_silgen_name("CGSSetConnectionProperty")
private func CGSSetConnectionProperty(_ cid: Int32, _ targetCID: Int32, _ key: CFString, _ value: CFTypeRef) -> Int32

/// Reference-counted pointing-hand cursor manager. Used on every macOS version instead of
/// SwiftUI `.pointerStyle`, which only applies while the app is active.
@MainActor
final class PointerCursorController {
    static let shared = PointerCursorController()

    private var activeTokens = Set<UUID>()
    private var isPushed = false

    /// Lets this app set the cursor while another app is frontmost. Call once at launch.
    static func enableBackgroundCursor() {
        let cid = _CGSDefaultConnection()
        let status = CGSSetConnectionProperty(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
        if status != 0 {
            AppLogger.shared.info("SetsCursorInBackground failed (\(status))", category: "ui")
        }
    }

    func enter(_ token: UUID) {
        activeTokens.insert(token)
        if !isPushed {
            isPushed = true
            NSCursor.pointingHand.push()
        }
        // Re-assert on every move: an inactive window gets no cursor rects, so AppKit or the
        // frontmost app may have put the arrow back since the push.
        NSCursor.pointingHand.set()
    }

    func leave(_ token: UUID) {
        activeTokens.remove(token)
        if isPushed && activeTokens.isEmpty {
            isPushed = false
            NSCursor.pop()
            NSCursor.arrow.set()
        }
    }

    func reset() {
        activeTokens.removeAll()
        if isPushed {
            isPushed = false
            NSCursor.pop()
            NSCursor.arrow.set()
        }
    }
}

private struct PointingHandCursorModifier: ViewModifier {
    let enabled: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var token = UUID()

    private var isActive: Bool { enabled && isEnabled }

    func body(content: Content) -> some View {
        content
            .onContinuousHover { phase in
                switch phase {
                case .active where isActive:
                    PointerCursorController.shared.enter(token)
                case .active, .ended:
                    PointerCursorController.shared.leave(token)
                }
            }
            .onChange(of: isActive) { _, active in
                if !active {
                    PointerCursorController.shared.leave(token)
                }
            }
            .onDisappear {
                PointerCursorController.shared.leave(token)
            }
    }
}

extension View {
    /// Shows the pointing-hand cursor on hover when enabled (automatically respects `.disabled(...)`).
    func pointingHandCursor(_ enabled: Bool = true) -> some View {
        modifier(PointingHandCursorModifier(enabled: enabled))
    }
}

/// Text-only button that brightens on hover, for secondary actions.
struct HoverHighlightTextStyle: ButtonStyle {
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isHovered ? Nocturne.title : Nocturne.secondary)
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .animation(.easeOut(duration: 0.12), value: isHovered)
            .pointingHandCursor()
    }
}
