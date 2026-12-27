import SwiftUI

/// L0~L4 autonomy slider with tappable level chips. Shared by the island drawer and the settings window.
struct AutonomySliderControl: View {
    @ObservedObject var engine: WorkstreamEngine

    var body: some View {
        let sliderBinding = Binding<Double>(
            get: { Double(engine.autonomyLevel.rawValue) },
            set: { newVal in
                let snapped = MasterAutonomyLevel(rawValue: Int(round(newVal))) ?? .simpleTasks
                if engine.autonomyLevel != snapped {
                    engine.autonomyLevel = snapped
                }
            }
        )

        VStack(spacing: Space.xs) {
            Slider(value: sliderBinding, in: 0...4, step: 1)
                .tint(engine.autonomyLevel.accentColor)
                .controlSize(.small)
                .pointingHandCursor()

            HStack(spacing: Space.xs) {
                ForEach(MasterAutonomyLevel.allCases) { lvl in
                    let selected = engine.autonomyLevel == lvl
                    Button {
                        engine.autonomyLevel = lvl
                    } label: {
                        VStack(spacing: 0) {
                            Text(lvl.shortCode)
                                .type(.micro, .bold, design: .monospaced)
                            Text(lvl.displayName)
                                .type(.micro, .medium)
                                .lineLimit(1)
                        }
                        .foregroundColor(selected ? lvl.accentColor : Nocturne.faint)
                        .frame(maxWidth: .infinity)
                        .surface(selected ? .tinted(lvl.accentColor) : .card, inset: Space.xs)
                    }
                    .buttonStyle(Pressable(wide: true))
                }
            }
        }
    }
}
