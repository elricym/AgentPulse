import AppKit
import SwiftUI
import XCTest
@testable import AgentPulse

final class PulseOrbColorTests: XCTestCase {
    private struct AverageRGB {
        let r: Double
        let g: Double
        let b: Double
    }

    @MainActor
    private func render(_ view: some View, scale: CGFloat = 2) throws -> NSBitmapImageRep {
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        let image = try XCTUnwrap(renderer.cgImage)
        return NSBitmapImageRep(cgImage: image)
    }

    /// Normalized sRGB chromaticity of visible stroke/glow pixels (peak channel = 1.0),
    /// excluding transparent pixels, dark fills and near-white eye core pixels.
    private func chromaticAverage(of bitmap: NSBitmapImageRep) throws -> AverageRGB {
        var rSum = 0.0, gSum = 0.0, bSum = 0.0, weightSum = 0.0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                guard color.alphaComponent > 0.25 else { continue }
                let r = Double(color.redComponent)
                let g = Double(color.greenComponent)
                let b = Double(color.blueComponent)
                if max(r, g, b) < 0.15 || min(r, g, b) > 0.85 { continue }
                let w = Double(color.alphaComponent)
                rSum += r * w
                gSum += g * w
                bSum += b * w
                weightSum += w
            }
        }
        XCTAssertGreaterThan(weightSum, 0)
        let peak = max(rSum, gSum, bSum)
        XCTAssertGreaterThan(peak, 0)
        return AverageRGB(r: rSum / peak, g: gSum / peak, b: bSum / peak)
    }

    @MainActor
    func testIslandStatusAndProviderModesRenderDistinctColors() throws {
        for size in [AgentPulse.ControlSize.small, AgentPulse.ControlSize.regular] {
            let idle = try chromaticAverage(of: render(PulseOrbView(mode: .idle, size: size, animated: false)))
            let claude = try chromaticAverage(of: render(PulseOrbView(mode: .working, tones: [.working(for: .claude)], size: size, animated: false)))
            let codex = try chromaticAverage(of: render(PulseOrbView(mode: .working, tones: [.working(for: .codex)], size: size, animated: false)))
            let agy = try chromaticAverage(of: render(PulseOrbView(mode: .working, tones: [.working(for: .agy)], size: size, animated: false)))
            let needInput = try chromaticAverage(of: render(PulseOrbView(mode: .needInput, size: size, animated: false)))
            let error = try chromaticAverage(of: render(PulseOrbView(mode: .error, size: size, animated: false)))

            // Idle is quiet cool slate (low chroma).
            let idleSpread = max(idle.r, idle.g, idle.b) - min(idle.r, idle.g, idle.b)
            XCTAssertLessThan(idleSpread, 0.20, "idle should be neutral slate at size \(size)")

            // Claude running is warm coral-orange (distinct from red error and yellow-amber needInput).
            XCTAssertGreaterThan(claude.r - claude.b, 0.40, "claude should be warm coral at size \(size)")
            XCTAssertGreaterThan(claude.g - error.g, 0.14, "claude coral should have more green than error red at size \(size)")
            XCTAssertGreaterThan(needInput.g - claude.g, 0.14, "needInput amber should have more green than claude coral at size \(size)")

            // Codex running is indigo / blue-violet (blue dominates, red slightly above green).
            XCTAssertGreaterThan(codex.b - codex.g, 0.35, "codex should be indigo/blue-violet at size \(size)")
            XCTAssertGreaterThan(codex.b - codex.r, 0.30, "codex should stay cool indigo at size \(size)")
            XCTAssertGreaterThan(codex.r - agy.r, 0.18, "codex indigo should carry clearly more violet-red than agy cyan at size \(size)")

            // AGY running is bright cyan-blue (both blue and green dominate red, clearly greener than codex indigo).
            XCTAssertGreaterThan(agy.b - agy.r, 0.50, "agy should be cyan-blue at size \(size)")
            XCTAssertGreaterThan(agy.g - agy.r, 0.35, "agy should carry cyan green channel at size \(size)")
            XCTAssertGreaterThan(agy.g - codex.g, 0.20, "agy cyan should be clearly distinct from codex indigo at size \(size)")

            // Need input is warm golden amber.
            XCTAssertGreaterThan(needInput.r - needInput.b, 0.45, "needInput should be warm amber at size \(size)")
            XCTAssertGreaterThan(needInput.g - needInput.b, 0.35, "needInput should carry amber green channel at size \(size)")

            // Error is crisp crimson red.
            XCTAssertGreaterThan(error.r - error.g, 0.45, "error should be red at size \(size)")
            XCTAssertGreaterThan(error.r - error.b, 0.45, "error should be red at size \(size)")
        }
    }

    @MainActor
    func testMultiProviderCycleHoldsEachColorAtLeastTwoSecondsAndFadesSmoothly() {
        for count in [2, 3] {
            let cycle = PulseOrbView.animationCycle(for: .working, toneCount: count)
            let slotDuration = cycle.duration / Double(count)
            let holdDuration = slotDuration * PulseOrbView.holdFraction
            let blendDuration = slotDuration * (1 - PulseOrbView.holdFraction)

            XCTAssertGreaterThanOrEqual(holdDuration, 2.0, "each provider must hold >= 2s for count=\(count)")
            XCTAssertGreaterThanOrEqual(blendDuration, 0.9, "each transition should fade in/out gently for count=\(count)")
            XCTAssertEqual(cycle.duration, PulseOrbMode.working.cycle.duration * Double(cycle.waveTurns), accuracy: 0.0001)
        }

        let tones: [NocturneRing.Tone] = [.workingClaude, .workingCodex, .workingAgy]
        // Inside slot 0's hold window -> exact Claude palette.
        XCTAssertEqual(NocturneRing.palette(for: tones, progress: 0.0, holdFraction: PulseOrbView.holdFraction), tones[0].palette)
        XCTAssertEqual(NocturneRing.palette(for: tones, progress: 0.20, holdFraction: PulseOrbView.holdFraction), tones[0].palette)

        // Midpoint of slot 0's fade window -> gently dimmed crossfade between Claude and Codex.
        let midTransition = (PulseOrbView.holdFraction + 1.0) / 2.0 / 3.0
        let blended = NocturneRing.palette(for: tones, progress: midTransition, holdFraction: PulseOrbView.holdFraction)
        XCTAssertNotEqual(blended, tones[0].palette)
        XCTAssertNotEqual(blended, tones[1].palette)
        let avgEndpointPeak = (max(tones[0].palette.line.r, tones[0].palette.line.g, tones[0].palette.line.b)
            + max(tones[1].palette.line.r, tones[1].palette.line.g, tones[1].palette.line.b)) / 2
        let midPeak = max(blended.line.r, blended.line.g, blended.line.b)
        XCTAssertLessThan(midPeak, avgEndpointPeak, "midpoint should gently fade out before fading in")
        XCTAssertGreaterThan(midPeak, 0.35, "fade should remain visible without blacking out")

        // Inside slot 1's hold window -> exact Codex palette; slot 2 -> exact AGY palette.
        XCTAssertEqual(NocturneRing.palette(for: tones, progress: 1.0 / 3.0 + 0.05, holdFraction: PulseOrbView.holdFraction), tones[1].palette)
        XCTAssertEqual(NocturneRing.palette(for: tones, progress: 2.0 / 3.0 + 0.05, holdFraction: PulseOrbView.holdFraction), tones[2].palette)
    }

    @MainActor
    func testBrandToneOverridesStatusColor() throws {
        let brandIdle = try chromaticAverage(of: render(PulseOrbView(mode: .idle, tone: .brand, size: AgentPulse.ControlSize.small, animated: false)))
        let statusIdle = try chromaticAverage(of: render(PulseOrbView(mode: .idle, size: AgentPulse.ControlSize.small, animated: false)))

        XCTAssertGreaterThan(brandIdle.r - brandIdle.b, 0.35)
        XCTAssertGreaterThan(brandIdle.r - statusIdle.r, 0.10)
    }
}
