import AppKit
import SwiftUI
import XCTest
@testable import AgentPulse

final class PeekReadingWindowTests: XCTestCase {
    private func makeItem(
        id: String = "card:1",
        reason: String = "需要确认方案",
        recommendation: String? = nil,
        evidence: String? = nil,
        origin: String? = nil,
        advice: String? = nil,
        transcriptPath: String? = nil
    ) -> MasterAttentionItem {
        MasterAttentionItem(
            id: id,
            workstreamID: "ws-1",
            projectName: "agent-pulse",
            title: reason,
            reason: reason,
            recommendation: recommendation,
            severity: .decision,
            primarySessionID: "claude-s1",
            createdAt: Date(),
            agent: .claude,
            hostApp: "Claude",
            evidence: evidence,
            evidenceOrigin: origin,
            masterAdvice: advice,
            transcriptPath: transcriptPath
        )
    }

    // MARK: - Document Parsing & Full Transcript Upgrade

    func testParseStripsKnownExcerptPrefixesAndKeepsMarkdown() {
        let markdown = "## 方案对比\n\n- 方案 A：复用 SQLite\n- 方案 B：拆独立 JSON"
        let item = makeItem(
            evidence: "回复原文片段\n\(markdown)",
            origin: "Master 建议 · L2",
            advice: "建议选方案 A"
        )

        let doc = PeekReadingDocument.parse(item: item, fullTranscriptMessage: nil)
        XCTAssertEqual(doc.badge, "回复正文")
        XCTAssertNil(doc.errorExcerpt)
        XCTAssertEqual(doc.body, markdown)
        XCTAssertEqual(doc.advice, "建议选方案 A")
        XCTAssertEqual(doc.origin, "Master 建议 · L2")
        XCTAssertFalse(doc.isFromTranscript)
    }

    func testParseSplitsCombinedErrorAndReplySections() {
        let item = makeItem(
            evidence: "错误片段\nBuild failed: missing symbol\n回复原文片段\n我定位到缺少 import Foundation，要我修复吗？"
        )

        let doc = PeekReadingDocument.parse(item: item, fullTranscriptMessage: nil)
        XCTAssertEqual(doc.badge, "错误与回复")
        XCTAssertEqual(doc.errorExcerpt, "Build failed: missing symbol")
        XCTAssertEqual(doc.body, "我定位到缺少 import Foundation，要我修复吗？")
        XCTAssertTrue(doc.copyableText.contains("Build failed: missing symbol"))
        XCTAssertTrue(doc.copyableText.contains("import Foundation"))
    }

    func testParseUpgradesClippedExcerptOnlyWhenTranscriptPrefixMatches() {
        let fullMessage = String(repeating: "第一段详细分析内容，包含架构对比与迁移步骤。", count: 15) + "\n\n## 结论\n建议直接采用方案 A。"
        let clipped = String(fullMessage.prefix(120)) + "…"
        let item = makeItem(evidence: "回复原文片段\n\(clipped)")

        let upgraded = PeekReadingDocument.parse(item: item, fullTranscriptMessage: fullMessage)
        XCTAssertEqual(upgraded.body, fullMessage)
        XCTAssertTrue(upgraded.isFromTranscript)

        let unrelated = PeekReadingDocument.parse(item: item, fullTranscriptMessage: "这是一条完全不同的其他轮次回复内容，而且足够长足够长足够长足够长足够长足够长足够长足够长足够长。")
        XCTAssertEqual(unrelated.body, clipped)
        XCTAssertFalse(unrelated.isFromTranscript)
    }

    func testParseFallsBackToTranscriptThenRecommendationThenReason() {
        let withTranscript = PeekReadingDocument.parse(
            item: makeItem(reason: "等待确认", recommendation: "建议详情", evidence: nil),
            fullTranscriptMessage: "## 完整正文\n\n这是从 transcript 读到的完整回复。"
        )
        XCTAssertEqual(withTranscript.badge, "最近回复")
        XCTAssertTrue(withTranscript.isFromTranscript)
        XCTAssertTrue(withTranscript.body.contains("完整正文"))
        XCTAssertEqual(withTranscript.advice, "建议详情")

        let withRec = PeekReadingDocument.parse(
            item: makeItem(reason: "等待确认", recommendation: "建议详情", evidence: nil),
            fullTranscriptMessage: nil
        )
        XCTAssertEqual(withRec.badge, "详情")
        XCTAssertEqual(withRec.body, "建议详情")
        XCTAssertNil(withRec.advice)

        let withReasonOnly = PeekReadingDocument.parse(
            item: makeItem(reason: "仅有标题摘要", recommendation: nil, evidence: "未收到事件原文"),
            fullTranscriptMessage: nil
        )
        XCTAssertEqual(withReasonOnly.badge, "摘要")
        XCTAssertEqual(withReasonOnly.body, "仅有标题摘要")
    }

    // MARK: - Full Transcript Extraction

    func testExtractLatestAssistantMessagePreservesMultilineMarkdownAndIgnoresThinking() {
        let claudeTranscript = """
        {"type":"user","message":{"role":"user","content":"分析一下缓存设计"}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"thinking","thinking":"内部思考过程不应展示"},{"type":"text","text":"## 缓存分析\\n\\n- 第一点：原子性\\n- 第二点：性能"}]}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","name":"Bash","input":{"command":"ls"}}]}}
        {"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"1","content":"ok"}]}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"thinking","thinking":"继续思考中"}]}}
        """
        XCTAssertEqual(
            TranscriptTailReader.extractLatestAssistantMessage(from: claudeTranscript),
            "## 缓存分析\n\n- 第一点：原子性\n- 第二点：性能"
        )

        let codexTranscript = """
        {"type":"event_msg","payload":{"type":"user_message","message":"检查改动"}}
        {"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"### 审查结果\\n\\n全部测试通过。"}}
        """
        XCTAssertEqual(
            TranscriptTailReader.extractLatestAssistantMessage(from: codexTranscript),
            "### 审查结果\n\n全部测试通过。"
        )

        let agyTranscript = """
        {"type":"USER_INPUT","content":"总结一下"}
        {"type":"PLANNER_RESPONSE","thinking":"internal","response":"# 总结\\n\\n已完成全部迁移。"}
        """
        XCTAssertEqual(
            TranscriptTailReader.extractLatestAssistantMessage(from: agyTranscript),
            "# 总结\n\n已完成全部迁移。"
        )

        // Real Antigravity transcript_full.jsonl uses `content` on PLANNER_RESPONSE and interleaves GENERIC tool logs.
        let agyContentTranscript = """
        {"type":"PLANNER_RESPONSE","content":"上一轮旧回复，不应出现。"}
        {"type":"USER_INPUT","content":"<USER_REQUEST>\\n检查弹窗时机\\n</USER_REQUEST>"}
        {"type":"PLANNER_RESPONSE","thinking":"先查日志","tool_calls":[{"name":"run_command"}]}
        {"type":"GENERIC","content":"Created At: 2026-12-21T10:24:37+08:00 Command output: noise"}
        {"type":"PLANNER_RESPONSE","thinking":"准备回复","content":"## 排查结论\\n\\n1. 补上 `fullyIdle` 过滤。\\n2. 要现在开始改吗？"}
        """
        XCTAssertEqual(
            TranscriptTailReader.extractLatestAssistantMessage(from: agyContentTranscript),
            "## 排查结论\n\n1. 补上 `fullyIdle` 过滤。\n2. 要现在开始改吗？"
        )

        // New user turn with no assistant text yet returns nil.
        let newTurn = claudeTranscript + "\n" + #"{"type":"user","message":{"role":"user","content":"下一轮问题"}}"#
        XCTAssertNil(TranscriptTailReader.extractLatestAssistantMessage(from: newTurn))
    }

    func testReadLatestAssistantMessagePrefersSiblingAntigravityFullTranscript() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentpulse-agy-full-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let compactURL = dir.appendingPathComponent("transcript.jsonl")
        let fullURL = dir.appendingPathComponent("transcript_full.jsonl")
        try #"{"type":"PLANNER_RESPONSE","content":"截断版本…","truncated_fields":["content"]}"#
            .write(to: compactURL, atomically: true, encoding: .utf8)
        try #"{"type":"PLANNER_RESPONSE","content":"这是 transcript_full.jsonl 里的完整正文内容。"}"#
            .write(to: fullURL, atomically: true, encoding: .utf8)

        let reader = TranscriptTailReader()
        XCTAssertEqual(
            reader.readLatestAssistantMessage(path: compactURL.path),
            "这是 transcript_full.jsonl 里的完整正文内容。"
        )
    }

    // MARK: - Side-by-Side Layout Geometry

    func testLayoutPlacesRightOfPeekOnStandardAndWideDisplays() {
        let doc = PeekReadingDocument(
            badge: "回复正文",
            errorExcerpt: nil,
            body: String(repeating: "这是一段适合在正文大窗中阅读的长文本内容。\n\n", count: 30),
            advice: nil,
            origin: nil,
            isFromTranscript: false
        )

        // 14" MacBook Pro (1512 x 982, menu bar 37pt, Dock bottom 60pt)
        let visible14 = NSRect(x: 0, y: 60, width: 1512, height: 885)
        let peek14 = NSRect(x: 506, y: 742, width: 500, height: 240)
        let res14 = PeekReadingLayout.computeFrame(
            for: doc,
            headline: "请确认方案",
            peekFrame: peek14,
            visibleFrame: visible14,
            topInset: 37
        )
        XCTAssertEqual(res14.placement, .right)
        XCTAssertEqual(res14.frame.minX, peek14.maxX + PeekReadingLayout.gap)
        XCTAssertLessThanOrEqual(res14.frame.maxX, visible14.maxX - PeekReadingLayout.screenMargin + 1)
        XCTAssertLessThanOrEqual(res14.frame.maxY, visible14.maxY)
        XCTAssertGreaterThanOrEqual(res14.frame.minY, visible14.minY + PeekReadingLayout.screenMargin)
        XCTAssertEqual(res14.frame.height, PeekReadingLayout.maxHeight)

        // 2560 x 1440 external display caps width at idealWidth for comfortable reading measure.
        let visibleWide = NSRect(x: 0, y: 50, width: 2560, height: 1365)
        let peekWide = NSRect(x: 1030, y: 1200, width: 500, height: 240)
        let resWide = PeekReadingLayout.computeFrame(
            for: doc,
            headline: "请确认方案",
            peekFrame: peekWide,
            visibleFrame: visibleWide,
            topInset: 25
        )
        XCTAssertEqual(resWide.placement, .right)
        XCTAssertEqual(resWide.frame.width, PeekReadingLayout.idealWidth)
    }

    func testLayoutSwitchesToLeftWhenRightSideIsTighterAndFallsBackBelowOnNarrowScreen() {
        let shortDoc = PeekReadingDocument(
            badge: "回复正文",
            errorExcerpt: nil,
            body: "简短回复内容。",
            advice: nil,
            origin: nil,
            isFromTranscript: false
        )

        // Dock on the right shrinks visibleFrame.maxX so left side has significantly more space.
        let rightDocked = NSRect(x: 0, y: 0, width: 1410, height: 945)
        let peek = NSRect(x: 506, y: 742, width: 500, height: 240)
        let resLeft = PeekReadingLayout.computeFrame(
            for: shortDoc,
            headline: "标题",
            peekFrame: peek,
            visibleFrame: rightDocked,
            topInset: 37
        )
        XCTAssertEqual(resLeft.placement, .left)
        XCTAssertEqual(resLeft.frame.maxX, peek.minX - PeekReadingLayout.gap)
        XCTAssertEqual(resLeft.frame.height, PeekReadingLayout.minHeight)

        // Narrow display (1024 x 768) where neither side fits minSideWidth -> places below peek.
        let narrow = NSRect(x: 0, y: 40, width: 1024, height: 703)
        let peekNarrow = NSRect(x: 262, y: 528, width: 500, height: 240)
        let resBelow = PeekReadingLayout.computeFrame(
            for: shortDoc,
            headline: "标题",
            peekFrame: peekNarrow,
            visibleFrame: narrow,
            topInset: 25
        )
        XCTAssertEqual(resBelow.placement, .below)
        XCTAssertEqual(resBelow.frame.maxY, peekNarrow.minY - PeekReadingLayout.gap)
        XCTAssertGreaterThanOrEqual(resBelow.frame.minX, narrow.minX + PeekReadingLayout.screenMargin)
        XCTAssertLessThanOrEqual(resBelow.frame.maxX, narrow.maxX - PeekReadingLayout.screenMargin)
    }

    // MARK: - Panel & Auto-Dismiss Coordination

    @MainActor
    func testHoverTrackingHostingViewAndReadingPanelShortcuts() throws {
        let hosting = HoverTrackingHostingView(rootView: Text("Reading"))
        XCTAssertTrue(hosting.acceptsFirstMouse(for: nil))
        hosting.frame = NSRect(x: 0, y: 0, width: 400, height: 400)
        hosting.updateTrackingAreas()
        XCTAssertTrue(hosting.trackingAreas.contains { $0.options.contains(.activeAlways) })

        let app = NSApplication.shared
        let previousMenu = app.mainMenu
        defer { app.mainMenu = previousMenu }
        app.mainMenu = nil
        EditMenu.install(on: app)

        let panel = PeekReadingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 480),
            styleMask: [.borderless, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(panel.canBecomeKey)

        let copyEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "c",
            charactersIgnoringModifiers: "c",
            isARepeat: false,
            keyCode: 8
        ))
        XCTAssertTrue(panel.performKeyEquivalent(with: copyEvent))
    }

    @MainActor
    func testPeekAutoDismissPausesWhileHoveringOrFocusingReadingWindow() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentpulse-reading-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let presenter = IslandPresenter()
        let store = StateStore()
        let engine = WorkstreamEngine(store: store, database: MasterDatabase(baseDir: tempDir))
        let coordinator = IslandPeekCoordinator(presenter: presenter, store: store, engine: engine)
        var readerKey = false
        coordinator.isReaderKey = { readerKey }
        try await Task.sleep(nanoseconds: 50_000_000)

        coordinator.autoDismissDelay = 0.08
        presenter.isHoveringReader = true
        coordinator.showPeek(makeItem(id: "decision:reader-hover"))
        XCTAssertEqual(presenter.phase, .peek)

        try await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertEqual(presenter.phase, .peek)

        // Switching from hovering reader to focusing reader still keeps peek open.
        readerKey = true
        presenter.isHoveringReader = false
        coordinator.interactionChanged()
        try await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertEqual(presenter.phase, .peek)

        // Leaving both resumes auto-dismiss.
        readerKey = false
        coordinator.interactionChanged()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(presenter.phase, .idle)
    }

    // MARK: - Master Feed Original Excerpts & Reading Targets

    func testFeedCardPersistsSourceExcerptAndResolvesReadingTarget() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentpulse-feed-excerpt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let db = MasterDatabase(baseDir: root)
        let now = Date()
        let rawExcerpt = "回复原文片段\n## 迁移方案\n\n已完成 schema 检查，建议先补单测再合并。"
        let card = MasterDecisionCard(
            id: "card-feed-1",
            createdAt: now,
            updatedAt: now,
            sessionID: "claude-s1",
            workstreamID: "ws-1",
            agent: .claude,
            projectName: "sample-lib",
            eventKind: "stop",
            headline: "Claude 询问是否补充单测",
            detail: "建议先跑完单测再合并。",
            state: .resolved,
            chosenOptionLabel: "运行单测",
            sourceExcerpt: rawExcerpt,
            transcriptPath: "/tmp/nonexistent-transcript.jsonl"
        )
        db.saveFeedItem(card)

        let loaded = try XCTUnwrap(db.loadFeedItems(limit: 10).first(where: { $0.id == card.id }))
        XCTAssertEqual(loaded.sourceExcerpt, rawExcerpt)
        XCTAssertEqual(loaded.transcriptPath, "/tmp/nonexistent-transcript.jsonl")

        let inline = PeekReadingDocument.inlineExcerpt(from: loaded.sourceExcerpt)
        XCTAssertEqual(inline, "## 迁移方案\n\n已完成 schema 检查，建议先补单测再合并。")

        let target = PeekReadingTarget.from(card: loaded, sessionName: "缓存迁移")
        XCTAssertEqual(target.id, "feed:card-feed-1")
        XCTAssertEqual(target.statusLabel, "已处理")
        XCTAssertEqual(target.sessionLabel, "缓存迁移 · Claude")
        XCTAssertEqual(target.document.badge, "回复正文")
        XCTAssertEqual(target.document.body, "## 迁移方案\n\n已完成 schema 检查，建议先补单测再合并。")
        XCTAssertEqual(target.document.origin, "已选择 · 运行单测")
    }

    func testFallbackHeuristicCardCapturesSourceExcerptAndTranscriptPath() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentpulse-fallback-excerpt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let triage = TriageEngine(database: MasterDatabase(baseDir: root))
        triage.updateReplyDeliveryMode(.visibleChat)
        triage.updateAutonomyLevel(.advisor)

        final class Capture: @unchecked Sendable {
            var card: MasterDecisionCard?
        }
        let capture = Capture()
        triage.onLiveSessionEvent = { [weak triage] event in
            guard let triage else { return }
            capture.card = triage.fallbackHeuristicDecision(for: event, workstreamID: nil, level: .advisor).card
        }

        let json = #"{"agent":"claude","event":"Stop","sessionId":"claude-feed-test","transcriptPath":"/tmp/demo.jsonl","lastAssistantMessage":"已完成重构，要我顺便跑一下测试吗？"}"#
        let request = try JSONDecoder().decode(HookGateRequest.self, from: Data(json.utf8))
        _ = triage.evaluate(request: request)

        let card = try XCTUnwrap(capture.card)
        XCTAssertEqual(card.transcriptPath, "/tmp/demo.jsonl")
        XCTAssertTrue(card.sourceExcerpt?.contains("已完成重构，要我顺便跑一下测试吗？") == true)
    }

    func testReadingTargetFromLiveSessionReadsTranscriptFullMessage() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("session-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let transcript = """
        {"type":"user","message":{"role":"user","content":"检查构建"}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"### 构建进度\\n\\n正在核对最后两个模块。"}]}}
        """
        try transcript.write(to: url, atomically: true, encoding: .utf8)

        let now = Date()
        let session = AgentSession(
            id: "claude-live-1",
            agent: .claude,
            status: .thinking,
            source: .hook,
            cwd: "/tmp/demo",
            projectName: "demo",
            summary: nil,
            currentTool: nil,
            toolDetail: nil,
            modelName: nil,
            pid: nil,
            startedAt: now,
            updatedAt: now,
            lastEvent: "PreToolUse",
            errorMessage: nil,
            transcriptPath: url.path,
            liveActivityText: "构建进度"
        )
        let target = PeekReadingTarget.from(session: session, sessionName: "构建排查")
        XCTAssertEqual(target.id, "session:claude-live-1")
        XCTAssertEqual(target.document.body, "### 构建进度\n\n正在核对最后两个模块。")
        XCTAssertTrue(target.document.isFromTranscript)
    }
}
