import SwiftUI

// Building blocks shared by both apps. They read tokens and add no numbers of their own.

// MARK: - Surfaces

/// What a surface is for. Its colours follow from that.
enum SurfaceRole: Equatable {
    case card, facts, well, raised
    /// Shows a ground only under the pointer.
    case quiet
    /// An answer the user can give. `pick` marks the suggested one.
    case option(pick: Bool)
    /// One of several settings.
    case choice(on: Bool)
    case field(focused: Bool)
    case tinted(Color)
    /// A solid patch for the main action of a page.
    case solid(Color)

    func fill(hovered: Bool) -> Color {
        switch self {
        case .card: hovered ? Nocturne.cardHover : Nocturne.card
        case .raised: hovered ? Nocturne.raised : Nocturne.cardHover
        case .quiet: hovered ? Nocturne.cardHover : .clear
        case .facts: Nocturne.facts
        case .well: Nocturne.well
        case .option(true): hovered ? Nocturne.pickHover : Nocturne.pick
        case .option(false): hovered ? Nocturne.optionHover : Nocturne.option
        case .choice(true): Nocturne.info.opacity(0.12)
        case .choice(false): hovered ? Nocturne.cardHover : Nocturne.card
        case .field: Nocturne.field
        case .tinted(let color): color.opacity(hovered ? 0.16 : 0.1)
        case .solid(let color): color.opacity(hovered ? 0.88 : 1)
        }
    }
    func border(hovered: Bool) -> Color {
        switch self {
        case .card: Nocturne.line
        case .facts, .raised, .quiet, .solid: .clear
        case .well: Nocturne.fieldBorder
        case .option(true): hovered ? Nocturne.pickHoverBorder : Nocturne.pickBorder
        case .option(false): hovered ? Nocturne.optionHoverBorder : Nocturne.optionBorder
        case .choice(true): Nocturne.info.opacity(0.45)
        case .choice(false): Nocturne.line
        case .field(let focused): focused ? Nocturne.fieldFocus : Nocturne.fieldBorder
        case .tinted(let color): color.opacity(0.3)
        }
    }
}

private struct SurfaceModifier: ViewModifier {
    let role: SurfaceRole
    let inset: CGFloat
    let radius: CGFloat?
    let hovered: Bool
    let style: RoundedCornerStyle
    @Environment(\.corner) private var outer

    func body(content: Content) -> some View {
        let own = radius ?? outer?.inner ?? Radius.m
        let shape = RoundedRectangle(cornerRadius: own, style: style)
        content
            .environment(\.corner, Corner(radius: own, inset: inset))
            .padding(inset)
            .background(shape.fill(role.fill(hovered: hovered)))
            .overlay(shape.strokeBorder(role.border(hovered: hovered), lineWidth: Stroke.hair).allowsHitTesting(false))
            .contentShape(shape)
    }
}

extension View {
    /// Puts the content on a rounded ground with the same distance on all four sides.
    /// Without a radius it takes the one that fits the container around it.
    func surface(_ role: SurfaceRole, inset: CGFloat = Space.m, radius: CGFloat? = nil, hovered: Bool = false) -> some View {
        modifier(SurfaceModifier(role: role, inset: inset, radius: radius, hovered: hovered, style: .continuous))
    }

    /// A text field whose ends are half circles while it is one line tall. What sits at its ends is round as well.
    /// Half circles have no flat part to ease into, and the continuous style draws a nick there.
    func fieldSurface(focused: Bool, height: CGFloat, inset: CGFloat = Space.s) -> some View {
        modifier(SurfaceModifier(role: .field(focused: focused), inset: inset, radius: Radius.round(height), hovered: false, style: .circular))
    }

    /// Declares a container drawn elsewhere, such as a window or a sheet.
    func container(radius: CGFloat, inset: CGFloat) -> some View {
        environment(\.corner, Corner(radius: radius, inset: inset))
    }

    /// A capsule of a fixed height, for tags and small buttons.
    func pill(_ role: SurfaceRole, height: CGFloat = ControlSize.compact, inset: CGFloat = Space.s, hovered: Bool = false) -> some View {
        let shape = Capsule(style: .circular)
        return padding(.horizontal, inset)
            .frame(minHeight: height)
            .background(shape.fill(role.fill(hovered: hovered)))
            .overlay(shape.strokeBorder(role.border(hovered: hovered), lineWidth: Stroke.hair).allowsHitTesting(false))
            .contentShape(shape)
    }

    /// A round ground for one icon.
    func disc(_ role: SurfaceRole, size: CGFloat = ControlSize.compact, hovered: Bool = false) -> some View {
        frame(width: size, height: size)
            .background(Circle().fill(role.fill(hovered: hovered)))
            .overlay(Circle().strokeBorder(role.border(hovered: hovered), lineWidth: Stroke.hair).allowsHitTesting(false))
            .contentShape(Circle())
    }
}

// MARK: - Buttons

/// Shows a press, and that a button cannot be used. On the Mac it also shows the pointing hand.
struct Pressable: ButtonStyle {
    /// Wide rows shrink less than small controls.
    var wide = false
    var dims = true
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(.rect)
            .opacity(configuration.isPressed ? 0.7 : enabled || !dims ? 1 : 0.4)
            .scaleEffect(configuration.isPressed ? (wide ? 0.99 : 0.96) : 1)
            .animation(Motion.press, value: configuration.isPressed)
            #if os(macOS)
            .pointingHandCursor()
            #endif
    }
}

/// The one button with a ground. The role says how much weight it carries.
struct PillButton: View {
    enum Weight { case main, warm, soft, plain }
    let title: String
    var icon: String?
    var weight = Weight.plain
    var tint: Color?
    var wide = false
    let action: () -> Void
    @State private var hovered = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.s) {
                Text(title)
                if let icon { Image(systemName: icon).imageScale(.small).accessibilityHidden(true) }
            }
            .type(Self.text, .semibold)
            .foregroundStyle(enabled ? ink : Nocturne.faint)
            .frame(maxWidth: wide ? .infinity : nil)
            .pill(enabled ? role : .raised, height: wide ? Self.wideHeight : Self.height, inset: Space.m, hovered: hovered && enabled)
        }
        .buttonStyle(Pressable(dims: false))
        .onHover { hovered = $0 }
    }

    private var role: SurfaceRole {
        switch weight {
        case .main: .solid(tint ?? Nocturne.info)
        case .warm: .option(pick: true)
        case .soft: .tinted(tint ?? Nocturne.info)
        case .plain: .raised
        }
    }
    private var ink: Color {
        switch weight {
        case .main: Nocturne.onTint
        case .warm: Nocturne.pickTitle
        case .soft: tint ?? Nocturne.info
        case .plain: tint ?? Nocturne.title
        }
    }
    #if os(iOS)
    private static let text = TypeSize.action
    private static let height = ControlSize.touch
    private static let wideHeight = PhonePage.button
    #else
    private static let text = TypeSize.label
    private static let height = ControlSize.compact
    private static let wideHeight = ControlSize.regular
    #endif
}

// MARK: - Rows

struct Keycap: View {
    let key: String
    var pick = false
    init(_ key: String, pick: Bool = false) {
        self.key = key
        self.pick = pick
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.least, style: .continuous)
        Text(key)
            .type(.caption, design: .monospaced)
            .foregroundStyle(pick ? Nocturne.pickDetail : Nocturne.secondary)
            .frame(width: ControlSize.small, height: ControlSize.small)
            .background(shape.fill(pick ? Nocturne.pickHover : Nocturne.key))
            .overlay(shape.strokeBorder(pick ? Nocturne.pickBorder : Nocturne.keyBorder, lineWidth: Stroke.hair))
            .accessibilityHidden(true)
    }
}

/// An answer: what it is, what follows from it, and whether Pulse suggests it. Both apps use this one.
struct AnswerRow: View {
    let title: String
    var detail = ""
    var key: String?
    var pick = false
    var hovered = false
    /// What a press does, for places without a confirming step.
    var effect: String?
    /// One line each at a known height, for the popup.
    var compact = false

    static let compactInset = Space.s
    static let compactHeight = ControlSize.medium + compactInset * 2

    var body: some View {
        HStack(spacing: Space.m) {
            if let key { Keycap(key, pick: pick) }
            words
            Spacer(minLength: Space.s)
            if let effect {
                Text(effect).type(.micro).foregroundStyle(pick ? Nocturne.pickDetail : Nocturne.faint).fixedSize()
            } else {
                Image(systemName: "chevron.right").type(.caption, .medium)
                    .foregroundStyle(pick ? Nocturne.pickDetail : Nocturne.faint)
            }
        }
        .frame(maxWidth: .infinity, minHeight: compact ? ControlSize.medium : Self.least, maxHeight: compact ? ControlSize.medium : nil,
               alignment: .leading)
        .surface(.option(pick: pick), inset: compact ? Self.compactInset : Space.m, hovered: hovered)
    }

    @ViewBuilder private var words: some View {
        if compact {
            VStack(alignment: .leading, spacing: Space.none) { name.lineLimit(1); if !detail.isEmpty { more.lineLimit(1) } }
        } else {
            #if os(macOS)
            // One line when both fit. Longer text wraps under the title instead of being cut.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: Space.m) { name.fixedSize(); more.fixedSize() }
                stacked
            }
            #else
            stacked
            #endif
        }
    }
    private var stacked: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            name.fixedSize(horizontal: false, vertical: true)
            if !detail.isEmpty { more.lineLimit(3).fixedSize(horizontal: false, vertical: true) }
        }
        .multilineTextAlignment(.leading)
    }
    private var name: some View {
        Text(title).type(compact ? .label : Self.text, .semibold).foregroundStyle(pick ? Nocturne.pickTitle : Nocturne.optionTitle)
    }
    private var more: some View {
        Text(detail).type(compact ? .micro : .small).foregroundStyle(pick ? Nocturne.pickDetail : Nocturne.optionDetail)
    }
    #if os(iOS)
    private static let text = TypeSize.reading
    private static let least = ControlSize.regular
    #else
    private static let text = TypeSize.body
    private static let least = ControlSize.small
    #endif
}

/// One of several settings, with room for something at its end.
struct ChoiceRow<End: View>: View {
    let title: String
    var detail: String?
    let on: Bool
    let action: () -> Void
    @ViewBuilder var end: End
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.s) {
                Image(systemName: on ? "largecircle.fill.circle" : "circle").type(.small, .medium)
                    .foregroundStyle(on ? Nocturne.info : Nocturne.faint)
                RowText(title: title, detail: detail)
                Spacer(minLength: Space.s)
                end
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .surface(.choice(on: on), inset: Space.s, hovered: hovered)
        }
        .buttonStyle(Pressable(wide: true))
        .onHover { hovered = $0 }
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

extension ChoiceRow where End == EmptyView {
    init(title: String, detail: String? = nil, on: Bool, action: @escaping () -> Void) {
        self.init(title: title, detail: detail, on: on, action: action) { EmptyView() }
    }
}

/// A name and the line that explains it.
struct RowText: View {
    let title: String
    var detail: String?
    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(title).type(Self.text, .medium).foregroundStyle(Nocturne.title)
            if let detail, !detail.isEmpty {
                Text(detail).type(Self.more).foregroundStyle(Nocturne.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.leading)
    }
    #if os(iOS)
    private static let text = TypeSize.reading, more = TypeSize.small
    #else
    private static let text = TypeSize.small, more = TypeSize.label
    #endif
}

struct StatusDot: View {
    let color: Color
    var body: some View { Circle().fill(color).frame(width: ControlSize.dot, height: ControlSize.dot).accessibilityHidden(true) }
}

// MARK: - Groups

/// A titled group of settings or details.
struct SectionCard<Content: View>: View {
    let title: String
    var caption: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(title).type(.body, .semibold).foregroundStyle(Nocturne.title).accessibilityAddTraits(.isHeader)
                if let caption {
                    Text(caption).type(Self.more).foregroundStyle(Nocturne.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(iOS)
        .surface(.card, inset: Space.l)
        #else
        .surface(.card, inset: Space.m, radius: Radius.xl)
        #endif
    }
    #if os(iOS)
    private static var more: TypeSize { .small }
    #else
    private static var more: TypeSize { .label }
    #endif
}

/// A line between rows of one group.
struct RowLine: View {
    var body: some View { Rectangle().fill(Nocturne.line).frame(height: Stroke.hair).accessibilityHidden(true) }
}

/// Results from the conversation as labelled rows.
struct FactsBox: View {
    let facts: CardFacts
    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            if !facts.title.isEmpty { Text(facts.title).type(.small).foregroundStyle(Nocturne.faint) }
            Grid(alignment: .topLeading, horizontalSpacing: Space.l, verticalSpacing: Space.s) {
                ForEach(Array(facts.rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        Text(row.label).foregroundStyle(Nocturne.secondary)
                        Text(row.value).foregroundStyle(Nocturne.body).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .type(Self.text)
            .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .surface(.facts)
    }
    #if os(iOS)
    private static let text = TypeSize.body
    #else
    private static let text = TypeSize.small
    #endif
}

/// A round button with one icon. The label is what it says to VoiceOver and, on the Mac, on hover.
struct RoundButton: View {
    let icon: String
    let label: String
    var role = SurfaceRole.raised
    var tint = Nocturne.secondary
    var size = ControlSize.medium
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon).type(glyph, size < ControlSize.large ? .semibold : .medium).foregroundStyle(tint)
                .disc(role, size: size, hovered: hovered)
        }
        .buttonStyle(Pressable())
        .onHover { hovered = $0 }
        #if os(macOS)
        .help(label)
        #endif
        .accessibilityLabel(Text(label))
    }
    private var glyph: TypeSize { size >= ControlSize.large ? .heading : size > ControlSize.small ? .label : .micro }
}

/// The send button at the end of a field. It lights up once there is something to send.
struct SendButton: View {
    let label: String
    let ready: Bool
    var size = ControlSize.medium
    let action: () -> Void
    var body: some View {
        RoundButton(icon: "arrow.up", label: label, role: .option(pick: ready), tint: ready ? Nocturne.pickTitle : Nocturne.faint,
                    size: size, action: action)
            .disabled(!ready)
    }
}
