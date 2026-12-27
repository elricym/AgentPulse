import SwiftUI

/// Single-surface Dynamic Island / MacBook Notch cutout shape with smooth animatable corner morphing.
/// When `concaveTop` is true, the top corners flare outward smoothly into the physical display bezel/notch.
struct NotchShape: InsettableShape {
    var topCornerRadius: CGFloat
    var bottomCornerRadius: CGFloat
    var concaveTop: Bool = true
    var insetAmount: CGFloat = 0

    func inset(by amount: CGFloat) -> NotchShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topCornerRadius, bottomCornerRadius) }
        set {
            topCornerRadius = newValue.first
            bottomCornerRadius = newValue.second
        }
    }

    func path(in rawRect: CGRect) -> Path {
        let rect = rawRect.insetBy(dx: insetAmount, dy: insetAmount)
        let w = max(0, rect.width)
        let h = max(0, rect.height)
        let tr = max(0, min(topCornerRadius, min(w * 0.25, h * 0.5)))
        let br = max(0, min(bottomCornerRadius, min(w * 0.45, h * 0.5)))

        var path = Path()

        if concaveTop && tr > 0.5 {
            // Top-left concave ear flaring into top bezel
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addQuadCurve(
                to: CGPoint(x: rect.minX + tr, y: rect.minY + tr),
                control: CGPoint(x: rect.minX + tr, y: rect.minY)
            )
            // Left vertical edge down to bottom-left corner
            path.addLine(to: CGPoint(x: rect.minX + tr, y: rect.maxY - br))
            // Bottom-left convex curve
            path.addQuadCurve(
                to: CGPoint(x: rect.minX + tr + br, y: rect.maxY),
                control: CGPoint(x: rect.minX + tr, y: rect.maxY)
            )
            // Bottom edge
            path.addLine(to: CGPoint(x: rect.maxX - tr - br, y: rect.maxY))
            // Bottom-right convex curve
            path.addQuadCurve(
                to: CGPoint(x: rect.maxX - tr, y: rect.maxY - br),
                control: CGPoint(x: rect.maxX - tr, y: rect.maxY)
            )
            // Right vertical edge up to top-right ear
            path.addLine(to: CGPoint(x: rect.maxX - tr, y: rect.minY + tr))
            // Top-right concave ear flaring into top bezel
            path.addQuadCurve(
                to: CGPoint(x: rect.maxX, y: rect.minY),
                control: CGPoint(x: rect.maxX - tr, y: rect.minY)
            )
            path.closeSubpath()
        } else {
            // Clean floating rounded capsule / panel for non-notch external monitors
            let topR = min(br, h * 0.5)
            path.addRoundedRect(in: rect, cornerSize: CGSize(width: topR, height: topR), style: .continuous)
        }

        return path
    }
}
