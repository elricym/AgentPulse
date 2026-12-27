import XCTest
@testable import AgentPulse

final class SessionReplySenderTests: XCTestCase {
    func testSupportedDesktopChatHostDetection() {
        XCTAssertEqual(SupportedDesktopChatHost.detect(bundleID: "com.anthropic.claudefordesktop"), .claudeDesktop)
        XCTAssertEqual(SupportedDesktopChatHost.detect(bundleID: "com.openai.codex"), .codexDesktop)
        XCTAssertEqual(SupportedDesktopChatHost.detect(bundleID: "com.t3tools.t3code"), .codexDesktop)
        XCTAssertEqual(SupportedDesktopChatHost.detect(bundleID: "com.google.antigravity"), .antigravity)
        XCTAssertEqual(SupportedDesktopChatHost.detect(bundleID: "com.google.antigravity.ide"), .antigravity)
        XCTAssertEqual(SupportedDesktopChatHost.detect(bundleID: "sh.paseo.desktop"), .paseo)

        // IDEs and standalone terminals must NOT be treated as supported AX desktop chat hosts
        XCTAssertNil(SupportedDesktopChatHost.detect(bundleID: "com.todesktop.230313mzl4w4u92")) // Cursor
        XCTAssertNil(SupportedDesktopChatHost.detect(bundleID: "com.microsoft.VSCode"))
        XCTAssertNil(SupportedDesktopChatHost.detect(bundleID: "dev.zed.Zed"))
        XCTAssertNil(SupportedDesktopChatHost.detect(bundleID: "com.mitchellh.ghostty"))
        XCTAssertNil(SupportedDesktopChatHost.detect(bundleID: "com.apple.Terminal"))
    }

    func testChatInputScorerAcceptsBottomComposerAcrossAllThreeHosts() {
        let win = CGRect(x: 100, y: 50, width: 1200, height: 800)

        let claudeComposer = ChatInputCandidateMetadata(
            role: "AXTextArea",
            subrole: "",
            title: "",
            description: "Reply to Claude...",
            placeholder: "Reply to Claude...",
            frame: CGRect(x: 420, y: 710, width: 720, height: 88),
            isEnabled: true,
            isFocused: false
        )
        let codexComposer = ChatInputCandidateMetadata(
            role: "AXTextArea",
            subrole: "",
            title: "",
            description: "Ask Codex anything",
            placeholder: "",
            frame: CGRect(x: 420, y: 720, width: 700, height: 76),
            isEnabled: true,
            isFocused: false
        )
        let agyComposer = ChatInputCandidateMetadata(
            role: "AXTextArea",
            subrole: "",
            title: "",
            description: "",
            placeholder: "Ask anything",
            frame: CGRect(x: 820, y: 720, width: 420, height: 84),
            isEnabled: true,
            isFocused: false
        )

        XCTAssertNotNil(ChatInputScorer.score(claudeComposer, inWindowFrame: win, host: .claudeDesktop))
        XCTAssertNotNil(ChatInputScorer.score(codexComposer, inWindowFrame: win, host: .codexDesktop))
        XCTAssertNotNil(ChatInputScorer.score(agyComposer, inWindowFrame: win, host: .antigravity))
    }

    func testChatInputScorerAcceptsObservedRealElectronComposers() {
        // Real AX snapshots observed from running macOS desktop apps:
        // Claude Desktop (depth 26, height 21), Codex (depth 32), Antigravity (depth 35), Paseo (depth 65)
        let claudeWin = CGRect(x: 57, y: 30, width: 1863, height: 1050)
        let claudeReal = ChatInputCandidateMetadata(
            role: "AXTextArea",
            subrole: "",
            title: "Prompt",
            description: "Prompt",
            placeholder: "Type / for commands",
            frame: CGRect(x: 656, y: 1008, width: 716, height: 21),
            isEnabled: true,
            isFocused: false
        )
        let codexWin = CGRect(x: 2061, y: 30, width: 1522, height: 976)
        let codexReal = ChatInputCandidateMetadata(
            role: "AXTextArea",
            subrole: "",
            title: "Work with Codex",
            description: "Work with Codex",
            placeholder: "",
            frame: CGRect(x: 2471, y: 906, width: 712, height: 40),
            isEnabled: true,
            isFocused: false
        )
        let agyWin = CGRect(x: 204, y: 96, width: 1455, height: 897)
        let agyReal = ChatInputCandidateMetadata(
            role: "AXTextArea",
            subrole: "",
            title: "",
            description: "Message input",
            placeholder: "",
            frame: CGRect(x: 677, y: 892, width: 758, height: 40),
            isEnabled: true,
            isFocused: false
        )
        let paseoWin = CGRect(x: 720, y: 30, width: 1200, height: 1050)
        let paseoReal = ChatInputCandidateMetadata(
            role: "AXTextArea",
            subrole: "",
            title: "",
            description: "Message agent...",
            placeholder: "Message the agent, tag @files, or use /commands and /skills",
            frame: CGRect(x: 1087, y: 965, width: 786, height: 46),
            isEnabled: true,
            isFocused: false
        )

        XCTAssertNotNil(ChatInputScorer.score(claudeReal, inWindowFrame: claudeWin, host: .claudeDesktop))
        XCTAssertNotNil(ChatInputScorer.score(codexReal, inWindowFrame: codexWin, host: .codexDesktop))
        XCTAssertNotNil(ChatInputScorer.score(agyReal, inWindowFrame: agyWin, host: .antigravity))
        XCTAssertNotNil(ChatInputScorer.score(paseoReal, inWindowFrame: paseoWin, host: .paseo))
    }

    func testChatInputScorerRejectsSearchEditorsSidebarsAndToolbars() {
        let win = CGRect(x: 0, y: 0, width: 1200, height: 800)

        // 1. Search bar
        let searchField = ChatInputCandidateMetadata(
            role: "AXTextField",
            subrole: "AXSearchField",
            title: "",
            description: "Search conversations",
            placeholder: "Search",
            frame: CGRect(x: 350, y: 650, width: 500, height: 36),
            isEnabled: true,
            isFocused: true
        )
        XCTAssertNil(ChatInputScorer.score(searchField, inWindowFrame: win, host: .antigravity))

        // 2. Tall code editor in Antigravity IDE
        let codeEditor = ChatInputCandidateMetadata(
            role: "AXTextArea",
            subrole: "",
            title: "SessionFocuser.swift",
            description: "Editor",
            placeholder: "",
            frame: CGRect(x: 260, y: 90, width: 560, height: 620),
            isEnabled: true,
            isFocused: true
        )
        XCTAssertNil(ChatInputScorer.score(codeEditor, inWindowFrame: win, host: .antigravity))

        // 3. Narrow left sidebar input
        let sidebarInput = ChatInputCandidateMetadata(
            role: "AXTextArea",
            subrole: "",
            title: "",
            description: "",
            placeholder: "Type here",
            frame: CGRect(x: 16, y: 680, width: 220, height: 40),
            isEnabled: true,
            isFocused: false
        )
        XCTAssertNil(ChatInputScorer.score(sidebarInput, inWindowFrame: win, host: .claudeDesktop))

        // 4. Top toolbar input
        let toolbarInput = ChatInputCandidateMetadata(
            role: "AXTextField",
            subrole: "",
            title: "",
            description: "Title",
            placeholder: "",
            frame: CGRect(x: 400, y: 20, width: 400, height: 32),
            isEnabled: true,
            isFocused: false
        )
        XCTAssertNil(ChatInputScorer.score(toolbarInput, inWindowFrame: win, host: .codexDesktop))

        // 5. Disabled composer
        let disabledComposer = ChatInputCandidateMetadata(
            role: "AXTextArea",
            subrole: "",
            title: "",
            description: "Reply to Claude",
            placeholder: "",
            frame: CGRect(x: 400, y: 700, width: 600, height: 80),
            isEnabled: false,
            isFocused: false
        )
        XCTAssertNil(ChatInputScorer.score(disabledComposer, inWindowFrame: win, host: .claudeDesktop))
    }

    func testDeliveryOutcomeBubbleFlag() {
        XCTAssertTrue(ReplyDeliveryOutcome.sentViaTmux(pane: "%1").didDeliverAsBubble)
        XCTAssertTrue(ReplyDeliveryOutcome.sentViaUI(appName: "Codex").didDeliverAsBubble)
        XCTAssertFalse(ReplyDeliveryOutcome.copiedAndFocused(appName: "Cursor", reason: "fallback").didDeliverAsBubble)
        XCTAssertFalse(ReplyDeliveryOutcome.copiedOnly(reason: "fallback").didDeliverAsBubble)
    }

    func testAntigravityConversationHeaderAndBreadcrumbMatching() {
        let win = CGRect(x: 308, y: 56, width: 1612, height: 961)
        let headerFrame = CGRect(x: 751, y: 62, width: 138, height: 28)
        let sidebarFrame = CGRect(x: 336, y: 527, width: 220, height: 31)

        XCTAssertEqual(
            AntigravityConversationMatcher.activeTitle(fromHeaderDescription: "Conversation: Agy 直接回复没有用"),
            "Agy 直接回复没有用"
        )
        XCTAssertNil(AntigravityConversationMatcher.activeTitle(fromHeaderDescription: "Project: fix_agy_direct_response"))
        XCTAssertNil(AntigravityConversationMatcher.activeTitle(fromHeaderDescription: "Conversation:   "))

        XCTAssertTrue(AntigravityConversationMatcher.isHeaderBreadcrumb(
            frame: headerFrame,
            windowFrame: win,
            label: "Conversation: Agy 直接回复没有用"
        ))
        XCTAssertTrue(AntigravityConversationMatcher.isHeaderBreadcrumb(
            frame: headerFrame,
            windowFrame: win,
            label: "Agy 直接回复没有用"
        ))
        XCTAssertFalse(AntigravityConversationMatcher.isHeaderBreadcrumb(
            frame: sidebarFrame,
            windowFrame: win,
            label: "Agy 直接回复没有用"
        ))

        XCTAssertTrue(AntigravityConversationMatcher.titlesMatch(
            active: "Agy 直接回复没有用",
            expected: "agy 直接回复没有用"
        ))
        XCTAssertTrue(AntigravityConversationMatcher.titlesMatch(
            active: "Yetone Alma Cross-Device...",
            expected: "Yetone Alma Cross-Device Interaction"
        ))
        XCTAssertFalse(AntigravityConversationMatcher.titlesMatch(
            active: "Yetone Alma Cross-Device Interaction",
            expected: "Agy 直接回复没有用"
        ))
    }

    func testAntigravityNativeQuestionOptionAndSubmitMatching() {
        XCTAssertTrue(AntigravityQuestionMatcher.isRecommended("(Recommended) 选项 A"))
        XCTAssertTrue(AntigravityQuestionMatcher.isRecommended("（推荐）选项 A"))
        XCTAssertFalse(AntigravityQuestionMatcher.isRecommended("选项 B"))

        XCTAssertEqual(AntigravityQuestionMatcher.stripRecommendedPrefix("(Recommended) 选项 A"), "选项 A")
        XCTAssertEqual(AntigravityQuestionMatcher.stripRecommendedPrefix("选项 B"), "选项 B")

        XCTAssertTrue(AntigravityQuestionMatcher.optionMatches(
            candidate: "(Recommended) 选项 A",
            target: "(Recommended) 选项 A"
        ))
        XCTAssertTrue(AntigravityQuestionMatcher.optionMatches(
            candidate: "(Recommended) 选项 A",
            target: "选项 A"
        ))
        XCTAssertFalse(AntigravityQuestionMatcher.optionMatches(
            candidate: "选项 A",
            target: "选项 B"
        ))

        XCTAssertTrue(AntigravityQuestionMatcher.isSubmitButton(title: "Submit ↵", description: ""))
        XCTAssertTrue(AntigravityQuestionMatcher.isSubmitButton(title: "Submit", description: ""))
        XCTAssertTrue(AntigravityQuestionMatcher.isSubmitButton(title: "", description: "提交"))
        XCTAssertFalse(AntigravityQuestionMatcher.isSubmitButton(title: "Skip", description: ""))
    }
}
