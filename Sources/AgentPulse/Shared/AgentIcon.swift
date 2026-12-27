import SwiftUI

/// Geometric badges for the three supported agents.
enum AgentMark: String, CaseIterable {
    case claude, codex, agy

    /// From the name an agent is shown and sent under.
    init?(name: String) { self.init(rawValue: name.lowercased()) }

    var product: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .agy: "Antigravity"
        }
    }

    var path: Path {
        var shape = Path()
        switch self {
        case .claude:
            // A speech bubble with a short tail.
            shape.addRoundedRect(in: CGRect(x: 0, y: 0, width: 24, height: 18), cornerSize: CGSize(width: 6, height: 6))
            shape.move(to: CGPoint(x: 5, y: 17))
            shape.addLine(to: CGPoint(x: 5, y: 23))
            shape.addLine(to: CGPoint(x: 13, y: 17))
            shape.closeSubpath()
        case .codex:
            shape.addRoundedRect(in: CGRect(x: 0, y: 0, width: 24, height: 20), cornerSize: CGSize(width: 4, height: 4))
            shape.move(to: CGPoint(x: 5, y: 5))
            shape.addLine(to: CGPoint(x: 11, y: 10))
            shape.addLine(to: CGPoint(x: 5, y: 15))
            shape.closeSubpath()
            shape.addRect(CGRect(x: 12, y: 13, width: 7, height: 2))
        case .agy:
            shape.move(to: CGPoint(x: 12, y: 0))
            shape.addLine(to: CGPoint(x: 24, y: 12))
            shape.addLine(to: CGPoint(x: 12, y: 24))
            shape.addLine(to: CGPoint(x: 0, y: 12))
            shape.closeSubpath()
        }
        return shape
    }
}

/// One agent's mark. It has no name of its own for VoiceOver unless nothing beside it says the name.
struct AgentIcon: View {
    let mark: AgentMark
    var speaks = false
    @ScaledMetric private var side: CGFloat

    init(_ mark: AgentMark, size: CGFloat = ControlSize.icon, speaks: Bool = false) {
        self.mark = mark
        self.speaks = speaks
        _side = ScaledMetric(wrappedValue: size, relativeTo: .body)
    }

    var body: some View {
        let shape = MarkShape(mark: mark)
        Group {
            switch mark {
            case .claude: shape.fill(Nocturne.claudeMark)
            // Drawn in one colour, dark on light and light on dark.
            case .codex: shape.fill(Nocturne.title, style: FillStyle(eoFill: true))
            case .agy:
                shape.fill(Nocturne.agyMarkBase).overlay {
                    LinearGradient(colors: Nocturne.agyMarkTop, startPoint: .init(x: 0.25, y: 0.5), endPoint: .init(x: 0.72, y: 0.5))
                        .mask(LinearGradient(stops: [.init(color: .black, location: 0.12), .init(color: .clear, location: 0.55)],
                                             startPoint: .top, endPoint: .bottom))
                        .clipShape(shape)
                }
            }
        }
        .frame(width: side, height: side)
        .accessibilityElement()
        .accessibilityLabel(mark.product)
        .accessibilityHidden(!speaks)
    }
}

private struct MarkShape: Shape {
    let mark: AgentMark
    func path(in rect: CGRect) -> Path {
        let source = mark.path, box = source.boundingRect
        let scale = min(rect.width / box.width, rect.height / box.height)
        return source.applying(CGAffineTransform(translationX: rect.midX, y: rect.midY)
            .scaledBy(x: scale, y: scale).translatedBy(x: -box.midX, y: -box.midY))
    }
}
