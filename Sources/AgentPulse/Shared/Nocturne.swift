import Observation
import SwiftUI

// Compiled into both the Mac app and the iOS app. Keep it free of AppKit and UIKit.

/// The interface language. Conversation text is never translated.
///
/// It is observable, so a view that calls `T` redraws on a switch without rebuilding its state or losing a draft.
@Observable final class PulseLanguage: @unchecked Sendable {
    static let key = "agentpulse.language"
    static let shared = PulseLanguage()
    private init() {}

    static var isEnglish: Bool {
        get { shared.english }
        set { shared.english = newValue }
    }
    /// Dates and times read in the interface language, whatever the system uses.
    static var locale: Locale { Locale(identifier: isEnglish ? "en" : "zh-Hans") }

    private var english: Bool {
        get {
            access(keyPath: \.english)
            return UserDefaults.standard.string(forKey: Self.key) == "en"
        }
        set { withMutation(keyPath: \.english) { UserDefaults.standard.set(newValue ? "en" : "zh", forKey: Self.key) } }
    }
}

func T(_ chinese: String, _ english: String) -> String { PulseLanguage.isEnglish ? english : chinese }

/// States are stored and sent between the Mac and the phone in Chinese. They are translated only where they are shown.
enum StateName {
    private static let english = [
        "待拍板": "Needs you", "已过时": "Expired", "已自动处理": "Handled automatically", "正在发送": "Sending",
        "已发送": "Sent", "已排队": "Queued", "结果未确认": "Not confirmed", "未发送": "Not sent", "已处理": "Handled",
        "正在处理": "Working", "已送达": "Delivered", "已回复": "Replied", "等你在 Mac 上确认": "Waiting for you on the Mac",
        "同步中": "Syncing", "空闲": "Idle", "出错了": "Error", "已停止": "Stopped", "正在停止": "Stopping", "失败": "Failed",
        "上一轮未完成": "Last turn unfinished", "历史记录": "History", "正在连接": "Connecting", "已接受": "Accepted",
        "执行中": "Running", "已完成": "Done", "本地会话": "Local session", "加载中": "Loading", "结果未知": "Not confirmed",
        "输出已截断": "Reply cut short", "已中止": "Stopped", "不处理": "Left alone", "已忽略": "Left alone",
        "已打开原窗口": "Opened its window", "已送达原会话": "Delivered", "沿用原权限": "same permissions",
        "切窗发送": "Sent through its window", "T3 已收到": "T3 has it", "T3 已排队": "Queued in T3",
        "已复制并切回原窗口": "Copied, window opened", "已复制（通道已失效）": "Copied (channel closed)",
        "已复制（请 ⌘V 发送）": "Copied (paste with ⌘V)", "已复制指令（后台派单已禁用）": "Copied",
        "已记入：下次先问我": "Noted: ask me next time", "已写入规则": "Rule saved", "会话记录": "History",
        // Where a passage comes from. Stored with it, so translated here as well.
        "回复原文片段": "From the reply", "会话记录摘录": "From the history", "工具参数摘录": "Tool input", "工具参数": "Tool input", "原生提问": "Native prompt",
        "错误片段": "Error", "错误详情": "Error details", "回复正文": "Reply", "错误与回复": "Error and reply", "最近回复": "Latest reply",
        "审批详情": "Approval details", "详情": "Details", "摘要": "Summary",
    ]

    /// Translates each known part of a label such as 「已发送 · 继续」. The user's own words stay as they are.
    static func shown(_ state: String) -> String {
        guard PulseLanguage.isEnglish else { return state }
        return state.components(separatedBy: " · ").enumerated().map { index, part in
            index == 0 || part == "沿用原权限" ? english[part] ?? part : part
        }.joined(separator: " · ")
    }
}

/// Results from the conversation, laid out as labelled rows. A row says so when something is not known.
struct CardFacts: Codable, Equatable, Sendable {
    struct Row: Codable, Equatable, Sendable {
        let label: String
        let value: String
    }
    var title: String
    var rows: [Row]

    static let maxRows = 6

    /// Keeps only rows whose figures appear in the conversation. A number nobody wrote is not evidence.
    static func grounded(title: String?, rows: [Row], in source: String) -> CardFacts? {
        let known = Set(numbers(in: source))
        let kept = rows.compactMap { row -> Row? in
            let label = row.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = row.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty, !value.isEmpty,
                  numbers(in: label + " " + value).allSatisfy(known.contains) else { return nil }
            return Row(label: String(label.prefix(24)), value: String(value.prefix(160)))
        }
        guard !kept.isEmpty else { return nil }
        let name = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return CardFacts(title: String(name.prefix(24)), rows: Array(kept.prefix(maxRows)))
    }

    private static func numbers(in text: String) -> [String] {
        text.replacingOccurrences(of: ",", with: "").matches(of: #/\d+(?:\.\d+)?/#).map { String($0.0) }
    }
}

/// The brand ring: fine lines drawn between two waves that meet at a bright point right of centre.
enum NocturneRing {
    enum Pose: Equatable { case calm, thinking, listening }

    struct Palette: Equatable {
        struct Channel: Equatable {
            let r: Double
            let g: Double
            let b: Double

            init(_ hex: UInt32) {
                r = Double(hex >> 16 & 0xFF) / 255
                g = Double(hex >> 8 & 0xFF) / 255
                b = Double(hex & 0xFF) / 255
            }

            init(r: Double, g: Double, b: Double) {
                self.r = r
                self.g = g
                self.b = b
            }

            var color: Color { Color(red: r, green: g, blue: b) }

            /// Gentle fade-out / fade-in RGB crossfade: dissolves cleanly from one provider to the next
            /// without sweeping through unrelated rainbow hues.
            func blended(toward other: Channel, by t: Double, dip: Double = 0.25) -> Channel {
                let f = min(max(t, 0), 1)
                if f <= 0 { return self }
                if f >= 1 { return other }
                let envelope = 1 - dip * sin(.pi * f)
                return Channel(
                    r: (r + (other.r - r) * f) * envelope,
                    g: (g + (other.g - g) * f) * envelope,
                    b: (b + (other.b - b) * f) * envelope
                )
            }
        }

        let line: Channel
        let rim: Channel
        let glow: Channel
        let dot: Channel

        func blended(toward other: Palette, by t: Double) -> Palette {
            Palette(
                line: line.blended(toward: other.line, by: t, dip: 0.28),
                rim: rim.blended(toward: other.rim, by: t, dip: 0.28),
                glow: glow.blended(toward: other.glow, by: t, dip: 0.35),
                dot: dot.blended(toward: other.dot, by: t, dip: 0.12)
            )
        }
    }

    /// Colour palette for the ring. `.brand` keeps the signature Nocturne gold;
    /// the status and provider tones distinguish idle, running (Claude / Codex / AGY), waiting-for-input and error states.
    enum Tone: Equatable {
        case brand
        case idle
        case working
        case workingClaude
        case workingCodex
        case workingAgy
        case attention
        case error

        var palette: Palette {
            switch self {
            case .brand:
                return Palette(line: .init(0xF5BF78), rim: .init(0xE8BD7C), glow: .init(0xFFC669), dot: .init(0xFFF9E6))
            case .idle:
                return Palette(line: .init(0x8D96A5), rim: .init(0x838C9B), glow: .init(0x9BA5B4), dot: .init(0xE2E6EC))
            case .working, .workingAgy:
                return Palette(line: .init(0x40D2F5), rim: .init(0x38C6EB), glow: .init(0x30CCFF), dot: .init(0xE8FAFF))
            case .workingClaude:
                return Palette(line: .init(0xF58453), rim: .init(0xE87A4B), glow: .init(0xFF7B42), dot: .init(0xFFF1E8))
            case .workingCodex:
                return Palette(line: .init(0x857DFF), rim: .init(0x7A72F5), glow: .init(0x766EFF), dot: .init(0xEFEFFF))
            case .attention:
                return Palette(line: .init(0xF8CC52), rim: .init(0xECC04A), glow: .init(0xFFD045), dot: .init(0xFFFBE6))
            case .error:
                return Palette(line: .init(0xFF525A), rim: .init(0xF04850), glow: .init(0xFF3E48), dot: .init(0xFFEAEF))
            }
        }
    }

    /// Samples a cycling tone sequence at `progress` in `[0, 1)`.
    /// Each tone holds steady for `holdFraction` of its slot, then fades gently into the next tone.
    static func palette(for tones: [Tone], progress: Double, holdFraction: Double = 0.68) -> Palette {
        guard let first = tones.first else { return Tone.brand.palette }
        guard tones.count > 1 else { return first.palette }
        var wrapped = progress.truncatingRemainder(dividingBy: 1)
        if wrapped < 0 { wrapped += 1 }
        let scaled = wrapped * Double(tones.count)
        let index = Int(floor(scaled)) % tones.count
        let local = scaled - floor(scaled)
        let clampedHold = min(max(holdFraction, 0), 0.99)
        if local <= clampedHold {
            return tones[index].palette
        }
        let raw = (local - clampedHold) / (1 - clampedHold)
        let smooth = raw * raw * raw * (raw * (raw * 6 - 15) + 10)
        let nextIndex = (index + 1) % tones.count
        return tones[index].palette.blended(toward: tones[nextIndex].palette, by: smooth)
    }

    /// Motion repeats every 2π, so frames can be rendered once and looped.
    static func draw(in context: GraphicsContext, size: CGSize, phase: Double, pose: Pose, tone: Tone = .brand) {
        draw(in: context, size: size, phase: phase, pose: pose, palette: tone.palette)
    }

    static func draw(in context: GraphicsContext, size: CGSize, phase: Double, pose: Pose, palette: Palette) {
        let side = min(size.width, size.height)
        let mini = side < 48
        let scale = side / 120
        func at(_ x: Double, _ y: Double) -> CGPoint {
            CGPoint(x: size.width / 2 + x * scale, y: size.height / 2 + y * scale)
        }
        let line = palette.line.color
        let rim = palette.rim.color
        let circle = Path(ellipseIn: CGRect(x: size.width / 2 - 56 * scale, y: size.height / 2 - 56 * scale,
                                           width: 112 * scale, height: 112 * scale))
        if side > ControlSize.small {
            context.fill(circle, with: .color(.black))
        }

        let amp: Double = pose == .thinking ? 0.42 : pose == .listening ? 0.72 : 1
        let eyeX = (pose == .thinking ? 15.0 : 34) + sin(phase) * 1.7
        let eyeY = (pose == .listening ? 4.0 : 0) + sin(phase + 0.9) * 3
        let eye = at(eyeX, eyeY)

        context.drawLayer { layer in
            layer.clip(to: circle)
            layer.blendMode = .plusLighter
            let count = mini ? 5 : 13
            let width = (mini ? 2.4 : 1.1) * scale
            for index in 0..<count {
                let u = Double(index) / Double(count - 1)
                let bend = amp * 5 * sin(phase + u * 2)
                for side in [-1.0, 1.0] {
                    var outer = Path()
                    outer.move(to: at(-55, side * 13))
                    outer.addCurve(to: eye, control1: at(-32, side * (38 + 32 * u) + bend),
                                   control2: at(26 + 48 * u, side * (42 + 32 * u)))
                    layer.stroke(outer, with: .color(line.opacity(0.21 + 0.2 * u)), lineWidth: width)
                    var fan = Path()
                    fan.move(to: eye)
                    fan.addCurve(to: at(57, side * 42), control1: at(40 + 24 * u, eyeY + side * (10 + 20 * u)),
                                 control2: at(57, side * (59 - 54 * u)))
                    layer.stroke(fan, with: .color(line.opacity(0.24)), lineWidth: width)
                }
                var wave = Path()
                wave.move(to: at(-56, -6 + 19 * u))
                wave.addCurve(to: eye, control1: at(-29 + 9 * u, -(41 - 19 * u) * amp + bend),
                              control2: at(1, amp * (30 - 25 * u) - bend))
                layer.stroke(wave, with: .color(line.opacity(0.49)), lineWidth: width)
            }
            let glow = (mini ? 20.0 : 19) * scale
            layer.fill(Path(ellipseIn: CGRect(x: eye.x - glow, y: eye.y - glow, width: glow * 2, height: glow * 2)),
                       with: .radialGradient(Gradient(colors: [palette.glow.color.opacity(0.75), .clear]),
                                             center: eye, startRadius: 0, endRadius: glow))
            let dot = (mini ? 7.0 : 5) * scale
            layer.fill(Path(ellipseIn: CGRect(x: eye.x - dot, y: eye.y - dot, width: dot * 2, height: dot * 2)),
                       with: .color(palette.dot.color))
        }
        context.stroke(circle, with: .color(rim), lineWidth: max(0.8, (mini ? 3 : 1.7) * scale))
    }
}
