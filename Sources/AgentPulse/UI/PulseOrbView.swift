import SwiftUI
import AppKit

enum PulseOrbMode: Equatable {
    case idle
    case working
    case needInput
    case error

    fileprivate var pose: NocturneRing.Pose {
        switch self {
        case .idle: return .calm
        case .working: return .thinking
        case .needInput, .error: return .listening
        }
    }

    var tone: NocturneRing.Tone {
        switch self {
        case .idle: return .idle
        case .working: return .working
        case .needInput: return .attention
        case .error: return .error
        }
    }

    /// One full turn of the ring's motion.
    var cycle: (duration: Double, frames: Int) {
        switch self {
        case .idle: return (6, 60)
        case .working: return (3.2, 64)
        case .needInput: return (4.3, 72)
        case .error: return (3.2, 64)
        }
    }

    static func from(severity: AttentionSeverity) -> PulseOrbMode {
        switch severity {
        case .error, .conflict:
            return .error
        case .decision, .stalled, .review:
            return .needInput
        }
    }
}

extension NocturneRing.Tone {
    static func working(for agent: AgentKind) -> Self {
        switch agent {
        case .claude: return .workingClaude
        case .codex: return .workingCodex
        case .agy: return .workingAgy
        }
    }
}

/// The brand ring on the Mac. By default its colour and motion follow `mode`;
/// pass `tones` to smoothly cycle through multiple running providers, or `tone: .brand` for decorative brand marks.
struct PulseOrbView: View {
    let mode: PulseOrbMode
    var tone: NocturneRing.Tone? = nil
    var tones: [NocturneRing.Tone] = []
    var size: CGFloat = 20
    var animated: Bool = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    static let holdFraction: Double = 0.68
    /// Minimum slot length so every running provider holds steady for >= 2s, then fades gently over ~1s.
    private static let minimumSlotDuration: Double = 3.2
    /// Frame rate per wave turn when cycling multiple tones (15 fps keeps fade-in/out smooth and memory light).
    private static let multiToneFramesPerTurn: Int = 48

    var resolvedTones: [NocturneRing.Tone] {
        if !tones.isEmpty { return tones }
        if let tone { return [tone] }
        return [mode.tone]
    }

    static func animationCycle(for mode: PulseOrbMode, toneCount: Int) -> (duration: Double, frames: Int, waveTurns: Int) {
        let base = mode.cycle
        guard toneCount > 1 else {
            return (base.duration, base.frames, 1)
        }
        let turns = max(toneCount, Int(ceil(Double(toneCount) * minimumSlotDuration / base.duration)))
        return (base.duration * Double(turns), multiToneFramesPerTurn * turns, turns)
    }

    var body: some View {
        if animated && !reduceMotion {
            OrbAnimation(orb: self, scale: displayScale)
                .allowsHitTesting(false)
                .frame(width: size, height: size)
        } else {
            still
        }
    }

    var still: some View { frame(at: 0) }

    func frame(at phase: Double, colorProgress: Double = 0) -> some View {
        let palette = NocturneRing.palette(for: resolvedTones, progress: colorProgress, holdFraction: Self.holdFraction)
        return Canvas { context, canvas in
            NocturneRing.draw(in: context, size: canvas, phase: phase, pose: mode.pose, palette: palette)
        }
        .frame(width: size, height: size)
    }
}

// Let the window server play the small frames without waking SwiftUI for every tick.
private struct OrbAnimation: NSViewRepresentable {
    let orb: PulseOrbView
    let scale: CGFloat

    final class Host: NSView {
        let sprite = CALayer()
        var key: Key?

        override func layout() {
            super.layout()
            sprite.frame = bounds
        }
    }

    struct Key: Equatable {
        let mode: PulseOrbMode
        let tones: [NocturneRing.Tone]
        let size: CGFloat
        let scale: CGFloat
    }

    func makeNSView(context: Context) -> Host {
        let view = Host()
        view.wantsLayer = true
        view.layer?.addSublayer(view.sprite)
        return view
    }

    func updateNSView(_ view: Host, context: Context) {
        let tones = orb.resolvedTones
        let key = Key(mode: orb.mode, tones: tones, size: orb.size, scale: scale)
        guard view.key != key else { return }
        let cycle = PulseOrbView.animationCycle(for: orb.mode, toneCount: tones.count)
        let frames = (0..<cycle.frames).compactMap { index -> CGImage? in
            let progress = Double(index) / Double(cycle.frames)
            let phase = 2 * .pi * Double(cycle.waveTurns) * progress
            let renderer = ImageRenderer(content: orb.frame(at: phase, colorProgress: progress))
            renderer.scale = scale
            return renderer.cgImage
        }
        guard let first = frames.first else { return }
        view.key = key
        view.sprite.contentsScale = scale
        view.sprite.contents = first
        let loop = CAKeyframeAnimation(keyPath: "contents")
        loop.values = frames
        loop.calculationMode = .discrete
        loop.duration = cycle.duration
        loop.repeatCount = .infinity
        view.sprite.add(loop, forKey: "pulse")
    }
}
