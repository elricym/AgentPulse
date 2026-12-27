import AppKit
import SwiftUI
import XCTest
@testable import AgentPulse

/// Keeps both apps on one set of tokens. A view that writes its own number, colour or untranslated label fails here.
final class DesignTokenTests: XCTestCase {
    private struct Line { let file: String, number: Int, text: String }

    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    /// Every file that draws interface, except the ring, whose geometry is its own, and the check tool.
    private func views() throws -> [Line] {
        let files = FileManager.default
        var urls: [URL] = []
        for folder in ["Sources/AgentPulse/UI", "Mobile/App"] {
            urls += try files.contentsOfDirectory(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil)
        }
        urls.append(root.appendingPathComponent("Sources/AgentPulse/Voice/VoiceInput.swift"))
        urls.append(root.appendingPathComponent("Sources/AgentPulse/Shared/Components.swift"))
        let skipped = ["NativeWindowCheck.swift", "PulseOrbView.swift"]
        return try urls.filter { $0.pathExtension == "swift" && !skipped.contains($0.lastPathComponent) }.flatMap { url in
            try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n").enumerated().compactMap { index, text in
                text.trimmingCharacters(in: .whitespaces).hasPrefix("//") ? nil : Line(file: url.lastPathComponent, number: index + 1, text: text)
            }
        }
    }

    private func offenders(_ pattern: String, except: (Line) -> Bool = { _ in false }) throws -> String {
        let regex = try NSRegularExpression(pattern: pattern)
        return try views().filter { line in
            regex.firstMatch(in: line.text, range: NSRange(line.text.startIndex..., in: line.text)) != nil && !except(line)
        }.map { "\($0.file):\($0.number) \($0.text.trimmingCharacters(in: .whitespaces))" }.joined(separator: "\n")
    }

    func testSpacingAndSizesComeFromTokens() throws {
        // Window and panel frames belong to AppKit and are not part of a layout.
        let found = try offenders(#"\.padding\((\.\w+, |\[[^\]]*\], )?-?[1-9]|[sS]pacing: [1-9]|\.lineSpacing\([1-9]|\b(minLength|width|height|minWidth|maxWidth|minHeight|maxHeight): [1-9]|\.system\(size: [0-9]|[^\w.]size: [1-9]"#) {
            $0.text.contains("NSRect") || $0.text.contains("NSSize")
        }
        XCTAssertEqual(found, "")
    }

    func testCornersAreTokensAndContinuous() throws {
        XCTAssertEqual(try offenders(#"cornerRadius: [0-9]|\.rect\(cornerRadius: (?!.*\.continuous)|RoundedRectangle\((?!.*(\.continuous|style: style))"#), "")
    }

    func testColoursComeFromTokens() throws {
        XCTAssertEqual(try offenders(#"0x[0-9A-Fa-f]{6}|Color\((red|white|hue|hex):|\b(Color)?\.(white|black|red|blue|green|orange|yellow|gray)\.opacity|foreground(Color|Style)\(\.(white|black|red|blue|green|orange|yellow|gray|primary|secondary)\)"#), "")
    }

    func testInterfaceTextHasBothLanguages() throws {
        let found = try offenders(#""[^"]*[\x{4E00}-\x{9FFF}]"#) { line in
            let text = line.text
            // States and quoted source labels are data. They are translated where they are shown.
            let isData = text.range(of: #"(case |== |!= |hasPrefix\(|contains\(|Set\(|\["|return "以下|title: "中文")"#, options: .regularExpression) != nil
            return text.contains("T(\"") || text.contains("verbatim:") || text.contains(": \"") && text.contains("T(") || isData || text.contains("PulseLanguage.isEnglish ?")
                || line.file == "PeekReadingView.swift" && line.number < 290
        }
        XCTAssertEqual(found, "")
    }

    func testDistancesSitOnTheGrid() {
        for value in Space.all + ControlSize.all + Radius.all {
            XCTAssertEqual(value.truncatingRemainder(dividingBy: Space.unit), 0, "\(value)")
        }
    }

    func testInnerCornersFollowTheOuterOnes() {
        XCTAssertEqual(Corner(radius: Radius.xxl, inset: Space.l).inner, Radius.m)
        XCTAssertEqual(Corner(radius: Radius.xl, inset: Space.m).inner, Radius.s)
        XCTAssertEqual(Corner(radius: Radius.s, inset: Space.l).inner, Radius.least, "Never sharp")
    }

    func testTextIsReadableInBothAppearances() throws {
        let grounds = [("ground", Nocturne.ground), ("sheet", Nocturne.sheet), ("facts", Nocturne.facts), ("well", Nocturne.well),
                       ("option", Nocturne.option), ("field", Nocturne.field)]
        let inks = [("title", Nocturne.title), ("body", Nocturne.body), ("secondary", Nocturne.secondary), ("faint", Nocturne.faint),
                    ("warm", Nocturne.warm), ("settled", Nocturne.settled), ("alert", Nocturne.alert), ("caution", Nocturne.caution),
                    ("info", Nocturne.info), ("later", Nocturne.later), ("claude", Nocturne.claude), ("codex", Nocturne.codex), ("agy", Nocturne.agy)]
        var pairs = grounds.flatMap { ground in inks.map { ($0, ground) } }
        pairs += [("pickTitle", Nocturne.pickTitle), ("pickDetail", Nocturne.pickDetail)].flatMap { ink in
            [("pick", Nocturne.pick), ("pickHover", Nocturne.pickHover)].map { (ink, $0) }
        }
        pairs += [("info", Nocturne.info), ("caution", Nocturne.caution)].map { (("onTint", Nocturne.onTint), $0) }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            for (ink, ground) in pairs {
                let ratio = try contrast(ink.1, ground.1, in: XCTUnwrap(NSAppearance(named: name)))
                XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(ink.0) on \(ground.0), \(name.rawValue)")
            }
        }
    }

    private func contrast(_ a: Color, _ b: Color, in appearance: NSAppearance) throws -> Double {
        var values: [Double] = []
        appearance.performAsCurrentDrawingAppearance {
            values = [a, b].compactMap { NSColor($0).usingColorSpace(.sRGB) }.map { color in
                func linear(_ part: CGFloat) -> Double { part <= 0.04045 ? part / 12.92 : pow((part + 0.055) / 1.055, 2.4) }
                return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent) + 0.0722 * linear(color.blueComponent)
            }
        }
        XCTAssertEqual(values.count, 2)
        return ((values.max() ?? 0) + 0.05) / ((values.min() ?? 1) + 0.05)
    }

    func testAgentMarksAreDrawnWhole() {
        for (mark, size) in [(AgentMark.claude, CGSize(width: 24, height: 23)), (.codex, CGSize(width: 24, height: 20)),
                             (.agy, CGSize(width: 24, height: 24))] {
            let box = mark.path.cgPath.boundingBoxOfPath
            XCTAssertEqual(box.width, size.width, accuracy: 1.5, mark.product)
            XCTAssertEqual(box.height, size.height, accuracy: 1.5, mark.product)
        }
        XCTAssertEqual(AgentKind.allCases.map { AgentMark(name: $0.displayName) }, AgentKind.allCases.map(\.mark),
                       "The phone finds the mark by the name the Mac sends")
    }

    func testStatesAreTranslatedOnlyWhenShown() {
        let saved = UserDefaults.standard.string(forKey: PulseLanguage.key)
        defer { UserDefaults.standard.set(saved, forKey: PulseLanguage.key) }
        PulseLanguage.isEnglish = true
        XCTAssertEqual(StateName.shown("已发送 · 继续"), "Sent · 继续", "The user's own words stay as written")
        XCTAssertEqual(StateName.shown("something new"), "something new")
        XCTAssertEqual(PeekReadingDocument.shownEvidence("回复原文片段\n请看 错误片段 这一行\n摘要"),
                       "From the reply\n请看 错误片段 这一行\n摘要", "Only the name of the source is translated")
        XCTAssertEqual(MobileBridge.cardState("已发送 · 继续"), "已发送", "Stored states do not change with the language")
        PulseLanguage.isEnglish = false
        XCTAssertEqual(StateName.shown("已发送 · 继续"), "已发送 · 继续")
    }
}
