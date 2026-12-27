import AppKit
import XCTest
@testable import AgentPulse

final class MenuBarIconTests: XCTestCase {
    /// The still ring has to tell a running session from an idle one.
    @MainActor func testWorkingAndIdleRingsDifferWithoutChangingSize() throws {
        let idle = MenuBarController.drawStatusOrb(mode: .idle)
        let working = MenuBarController.drawStatusOrb(mode: .working)
        XCTAssertEqual(idle.size, working.size)
        XCTAssertNotEqual(try XCTUnwrap(idle.tiffRepresentation), try XCTUnwrap(working.tiffRepresentation))
    }

    @MainActor func testStatusRingIsWhiteWithTransparentGaps() throws {
        for mode in [PulseOrbMode.idle, .working, .needInput, .error] {
            let icon = MenuBarController.drawStatusOrb(mode: mode)
            XCTAssertFalse(icon.isTemplate)
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(icon.cgImage(forProposedRect: nil, context: nil, hints: nil)))
            var rows = Set<Int>()
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                    guard color.alphaComponent > 0.1 else { continue }
                    rows.insert(y)
                    XCTAssertGreaterThan(min(color.redComponent, color.greenComponent, color.blueComponent), 0.98)
                }
            }
            XCTAssertTrue((32...34).contains(rows.count))
            XCTAssertEqual(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 3)?.alphaComponent, 0)
        }
    }
}
