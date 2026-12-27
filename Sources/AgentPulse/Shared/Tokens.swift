import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

// The only place that holds raw sizes and colours. Compiled into both apps.
// Views name a token. `DesignTokenTests` fails when one writes a number instead.

/// Distances. Every step is a multiple of 4.
enum Space {
    static let unit: CGFloat = 4
    static let none: CGFloat = 0
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 20
    static let xxl: CGFloat = 24
    static let xxxl: CGFloat = 32
    static let all = [none, xs, s, m, l, xl, xxl, xxxl]
}

/// Heights of things people press, and of the icons in them.
enum ControlSize {
    static let dot: CGFloat = 8
    static let mark: CGFloat = 12
    static let icon: CGFloat = 16
    static let small: CGFloat = 20
    static let compact: CGFloat = 24
    static let medium: CGFloat = 28
    static let regular: CGFloat = 32
    static let large: CGFloat = 40
    /// The smallest comfortable target for a thumb.
    static let touch: CGFloat = 44
    static let all = [dot, mark, icon, small, compact, medium, regular, large, touch]
}

/// Lines, which are drawn and so do not take part in the spacing grid.
enum Stroke {
    static let hair: CGFloat = 1
    static let accent: CGFloat = 2
}

enum Motion {
    /// Shared by the native window resize and the SwiftUI corners and content.
    static let morphSpring = Spring(response: 0.40, dampingRatio: 0.82)
    static let morph = Animation.spring(morphSpring)
    static let press = Animation.easeOut(duration: 0.12)
    static let page = Animation.easeOut(duration: 0.22)
}

/// Outer corners. Anything inside one gets its radius from `Corner.inner`.
enum Radius {
    static let least: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 20
    static let xxl: CGFloat = 28
    /// What a phone page and its sheets count as. The system draws those corners to match the screen.
    static let screen: CGFloat = 36
    static let all = [least, s, m, l, xl, xxl, screen]
    /// The radius that rounds off the ends of something this tall.
    static func round(_ height: CGFloat) -> CGFloat { height / 2 }
}

/// The phone's page. Header, text, choices, sheets and dock share one distance to the edge.
enum PhonePage {
    static let inset = Space.xl
    /// Longer lines are hard to read when the phone is turned or unfolded.
    static let widest = Space.unit * 160
    static let button = Space.unit * 12
    static let dock = Space.unit * 14
    static let orb = Space.unit * 26
    /// The pinned choices may take this much of a page. Beyond it they scroll with the text.
    static let choicesShare = 0.5
}

/// Follows the shape of the notch in the screen, so it stays off the grid.
enum NotchEdge {
    static let ear: CGFloat = 6
}

/// How much of the screen the island takes in each state.
enum IslandSize {
    static let alertWing = Space.unit * 12
    static let activityWing = Space.unit * 10
    /// Each side of the virtual notch when a label is shown. The label may span the centre there.
    static let labelWing = Space.unit * 18
    static let pillLabel = CGSize(width: Space.unit * 65, height: ControlSize.regular)
    static let pillAlert = CGSize(width: Space.unit * 38, height: ControlSize.regular)
    static let pillActivity = CGSize(width: Space.unit * 29, height: ControlSize.medium)
    static let popupBesideNotch = Space.unit * 125
    static let popupFloating = Space.unit * 116
    static let page = CGSize(width: Space.unit * 166, height: Space.unit * 164)
    static let tallest = Space.unit * 175
}

/// A container's corner and the distance to what sits inside it.
struct Corner: Equatable {
    var radius: CGFloat
    var inset: CGFloat
    /// The radius that keeps the gap even all the way round the bend.
    var inner: CGFloat { max(Radius.least, radius - inset) }
}

private struct CornerKey: EnvironmentKey { static let defaultValue: Corner? = nil }
extension EnvironmentValues {
    /// The nearest container, set by `surface`.
    var corner: Corner? {
        get { self[CornerKey.self] }
        set { self[CornerKey.self] = newValue }
    }
}

/// Text sizes. On the phone they follow the reader's text size setting.
enum TypeSize: CGFloat, CaseIterable {
    case micro = 10, caption = 11, label = 12, small = 13, body = 14, reading = 15, action = 16
    case heading = 18, title = 20, question = 22, display = 28

    var style: Font.TextStyle {
        switch self {
        case .micro, .caption: .caption2
        case .label, .small: .footnote
        case .body, .reading, .action: .body
        case .heading, .title, .question: .title3
        case .display: .largeTitle
        }
    }
}

private struct TypeModifier: ViewModifier {
    @ScaledMetric private var size: CGFloat
    let weight: Font.Weight
    let design: Font.Design
    init(_ type: TypeSize, weight: Font.Weight, design: Font.Design) {
        _size = ScaledMetric(wrappedValue: type.rawValue, relativeTo: type.style)
        self.weight = weight
        self.design = design
    }
    func body(content: Content) -> some View { content.font(.system(size: size, weight: weight, design: design)) }
}

extension View {
    func type(_ type: TypeSize, _ weight: Font.Weight = .regular, design: Font.Design = .default) -> some View {
        modifier(TypeModifier(type, weight: weight, design: design))
    }
}

/// Colours by meaning, each with a light and a dark value. Warmth marks advice and the recommended choice only.
enum Nocturne {
    // Text
    static let title = pair(0x1C1B19, 0xEAE9E6)
    static let body = pair(0x35343A, 0xD2D2D3)
    static let secondary = pair(0x5C5B63, 0xA0A0A9)
    static let faint = pair(0x6A6971, 0x93939B)

    // Grounds, from the window up
    static let ground = pair(0xF8F7F4, 0x000000)
    static let sheet = pair(0xFBFAF8, 0x171718)
    static let facts = pair(0xEFEDE8, 0x111112)
    static let well = pair(0xFFFFFF, 0x090909)
    static let card = ink(light: 0.04, dark: 0.055)
    static let cardHover = ink(light: 0.07, dark: 0.085)
    static let raised = ink(light: 0.08, dark: 0.11)
    static let line = ink(light: 0.09, dark: 0.07)
    static let lineStrong = ink(light: 0.18, dark: 0.14)

    // Choices
    static let option = pair(0xFFFFFF, 0x171719)
    static let optionBorder = pair(0xDEDCD6, 0x242427)
    static let optionHover = pair(0xF3F1EC, 0x1E1E21)
    static let optionHoverBorder = pair(0xC6C3BB, 0x3A3A3F)
    static let optionTitle = pair(0x2B2A2F, 0xD5D5D6)
    static let optionDetail = pair(0x5C5B63, 0xA6A6AD)
    static let pick = pair(0xF6EEDF, 0x23211E)
    static let pickBorder = pair(0xCDB88F, 0x584F41)
    static let pickTitle = pair(0x5A4319, 0xE5D5B9)
    static let pickDetail = pair(0x6B5B3E, 0xBBB6AD)
    static let pickHover = pair(0xF0E4CD, 0x2B2925)
    static let pickHoverBorder = pair(0xB39A68, 0x766B58)

    // Fields and keys
    static let field = pair(0xFFFFFF, 0x0E0E0F)
    static let fieldBorder = pair(0xD9D6CF, 0x282829)
    static let fieldFocus = pair(0xA88F5E, 0x716858)
    static let key = pair(0xF0EEE9, 0x1B1B1D)
    static let keyBorder = pair(0xCFCCC4, 0x38383C)

    // Meaning
    static let warm = pair(0x7A5C24, 0xD2C1A6)
    static let settled = pair(0x2B6B52, 0x9DC7B5)
    static let alert = pair(0xA63D2C, 0xD98F82)
    static let caution = pair(0x7D5A12, 0xD9BF92)
    static let info = pair(0x3C5A85, 0xA9BAD2)
    static let later = pair(0x65568A, 0xA79CC2)

    /// Text and glyphs on a solid patch of one of the colours above.
    static let onTint = pair(0xFFFFFF, 0x000000)
    /// Dims what is behind a drawer.
    static let scrim = rgb(0x000000).opacity(0.45)

    // Who is speaking
    static let claude = pair(0x9A4F33, 0xD29A86)
    static let codex = pair(0x3F5C8C, 0xB5C4DE)
    static let agy = pair(0x2F6A66, 0xA8C6C4)

    /// The makers' own colours for their marks. The same in both appearances.
    static let claudeMark = rgb(0xD97757)
    static let agyMarkBase = rgb(0x3186FF)
    static let agyMarkTop = [rgb(0x7AC46F), rgb(0xEEB92F), rgb(0xF7963B), rgb(0xFF4641)]

    // Progress
    static let railCurrent = pair(0x8F7440, 0xB3A58E)
    static let railPast = pair(0xA8A59D, 0x565658)
    static let railRest = pair(0xDCD9D2, 0x2A2A2D)
    static let railLater = pair(0x8D7FB0, 0x867CA0)

    /// The part of the screen the notch belongs to. Never follows the appearance.
    static let hardware = rgb(0x000000)

    static func pair(_ light: UInt32, _ dark: UInt32) -> Color {
        adaptive(light: (light, 1), dark: (dark, 1))
    }
    /// A veil of the text colour, for grounds that must work on top of each other.
    static func ink(light: Double, dark: Double) -> Color {
        adaptive(light: (0x1C1B19, light), dark: (0xFFFFFF, dark))
    }
    /// A fixed colour. Only for the ring, the notch and the agents' marks.
    static func rgb(_ value: UInt32) -> Color {
        let (r, g, b) = parts(value)
        return Color(red: r, green: g, blue: b)
    }

    private static func parts(_ value: UInt32) -> (Double, Double, Double) {
        (Double(value >> 16 & 0xFF) / 255, Double(value >> 8 & 0xFF) / 255, Double(value & 0xFF) / 255)
    }
    private static func adaptive(light: (UInt32, Double), dark: (UInt32, Double)) -> Color {
        #if canImport(UIKit)
        return Color(uiColor: UIColor { traits in
            let (value, alpha) = traits.userInterfaceStyle == .dark ? dark : light
            let (r, g, b) = parts(value)
            return UIColor(red: r, green: g, blue: b, alpha: alpha)
        })
        #else
        return Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let (value, alpha) = isDark ? dark : light
            let (r, g, b) = parts(value)
            return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
        })
        #endif
    }
}
