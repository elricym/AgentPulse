import XCTest
@testable import AgentPulse

/// Keeps every word written for a model in one file and in English.
final class MasterPromptsTests: XCTestCase {
    private var master: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/AgentPulse/Master")
    }

    private func event(_ kind: String, text: String? = nil) -> TriageEngine.LiveSessionEvent {
        TriageEngine.LiveSessionEvent(gateID: "g1", agent: .claude, eventKind: kind, sessionID: "claude-demo", cwd: "/tmp",
            projectName: "demo", userPrompt: nil, lastAssistantMessage: text, questionJSON: nil, errorMessage: nil,
            transcriptPath: nil, terminationReason: nil, createdAt: Date(), sourceExcerpt: "", holdsBlockingGate: false)
    }

    private func chinese(in text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { (0x3000...0x9FFF).contains($0.value) || (0xFF00...0xFFEF).contains($0.value) }))
    }

    func testPromptsAreWrittenInEnglish() throws {
        let source = try String(contentsOf: master.appendingPathComponent("MasterPrompts.swift"), encoding: .utf8)
        XCTAssertEqual(chinese(in: source), "", "Write prompts in English")
        XCTAssertTrue(MasterMCPServer.scriptSource.contains(MasterPrompts.toolDefinitions))
    }

    func testPromptsAreNotWrittenOutsideTheirFile() throws {
        for url in try FileManager.default.contentsOfDirectory(at: master, includingPropertiesForKeys: nil)
        where url.pathExtension == "swift" && url.lastPathComponent != "MasterPrompts.swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            for (index, line) in text.components(separatedBy: "\n").enumerated() {
                // `message:` on its own line belongs to a tool result. Activity log lines are for the user.
                let inline = line.firstMatch(of: #/(?:[pP]romptBody|continuePrompt): "|appendFeedbackForMaster\("|MasterControlResponse\(.*message: (?!"ok")(?:T\()?"|^\s*message: (?:T\()?"/#)
                XCTAssertTrue(inline == nil, "\(url.lastPathComponent):\(index + 1) belongs in MasterPrompts")
            }
        }
    }

    func testCardsKeepTheInterfaceLanguage() {
        for kind in ["stop", "question", "error"] {
            let chinese = MasterPrompts.sessionEvent(event(kind), english: false)
            XCTAssertTrue(chinese.contains("card_language: Simplified Chinese"), kind)
            XCTAssertEqual(self.chinese(in: chinese), "", kind)
            XCTAssertTrue(MasterPrompts.sessionEvent(event(kind), english: true).contains("card_language: English"), kind)
        }
        XCTAssertTrue(MasterPrompts.sessionEvent(event("stop", text: "改好了。"), english: true).contains("改好了。"), "Quotes stay as written")
    }

    func testFallbackButtonsSendWhatTheySay() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let triage = TriageEngine(database: MasterDatabase(baseDir: root))
        for (kind, text) in [("error", "编译失败"), ("stop", "要我运行测试吗？"), ("stop", "接下来怎么做？")] {
            let card = try XCTUnwrap(triage.fallbackHeuristicDecision(for: event(kind, text: text), workstreamID: nil, level: .advisor).card)
            let reply = try XCTUnwrap(card.options.first { $0.kind == .reply })
            XCTAssertEqual(reply.instruction(fallback: reply.label), reply.label)
        }
        let auto = triage.fallbackHeuristicDecision(for: event("stop", text: "要我运行测试吗？"), workstreamID: nil, level: .fullAuto)
        XCTAssertEqual(auto.continuePrompt, MasterPrompts.runTests)
    }
}
