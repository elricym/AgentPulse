import XCTest
@testable import AgentPulse

final class PeekCompactTests: XCTestCase {
    func testShortLabelExpandsWithoutChangingReply() {
        let action = MasterActionOption(id: "a", label: "继续", kind: .reply,
            replyText: "  只跑登录回归测试，暂不发布。 ", rationale: "登录流程刚修改，尚未验证。")
        XCTAssertEqual(action.displayAction, "只跑登录回归测试，暂不发布。")
        XCTAssertEqual(action.supportingText(fallback: ""), "登录流程刚修改，尚未验证。")
        XCTAssertEqual(action.effectLabel(live: true), "直接回复")
        XCTAssertEqual(action.effectLabel(live: false), "复制并打开窗口")
        XCTAssertEqual(action.label, "继续")
        XCTAssertEqual(action.instruction(fallback: ""), "只跑登录回归测试，暂不发布。")
    }

    func testReplacementPreservesVoiceTargetAndSizesForEachAction() {
        var item = MasterAttentionItem(id: "gate", workstreamID: "", projectName: "demo",
            title: "", reason: "", recommendation: nil, severity: .decision, primarySessionID: nil,
            createdAt: Date(), isAwaitingMaster: true)
        let replacement = MasterAttentionItem(id: "card", workstreamID: "", projectName: "demo",
            title: "", reason: "", recommendation: nil, severity: .decision, primarySessionID: nil,
            createdAt: Date(), cardID: "card", supersedesID: item.id)
        XCTAssertEqual(item.voiceTarget, replacement.voiceTarget)
        let base = PeekLayout.contentHeight(for: item)
        item.options = [MasterActionOption(id: "open", label: "查看", kind: .focus)]
        XCTAssertEqual(PeekLayout.contentHeight(for: item), base)
        item.options.append(MasterActionOption(id: "1", label: "选项一", kind: .reply))
        XCTAssertEqual(PeekLayout.contentHeight(for: item), base + PeekLayout.sectionSpacing + AnswerRow.compactHeight)
        item.options.append(MasterActionOption(id: "2", label: "选项二", kind: .reply))
        item.masterAdvice = "使用选项一"
        XCTAssertEqual(PeekLayout.contentHeight(for: item), base + 2 * PeekLayout.sectionSpacing +
            PeekLayout.adviceHeight + 2 * AnswerRow.compactHeight + PeekLayout.buttonSpacing)
    }

    @MainActor
    func testCompactActivityLabelPrefersLiveAssistantOutputOverToolName() {
        let now = Date()
        var session = AgentSession(
            id: "s1",
            agent: .claude,
            status: .tool,
            source: .hook,
            cwd: "/tmp/demo",
            projectName: "demo",
            summary: nil,
            currentTool: "Bash",
            toolDetail: "swift test",
            modelName: nil,
            pid: nil,
            startedAt: now,
            updatedAt: now,
            lastEvent: "PreToolUse",
            errorMessage: nil,
            liveActivityText: "先检查候选库每行带哪些字段"
        )
        XCTAssertEqual(IslandPeekCoordinator.compactActivityLabel(session), "先检查候选库每行带哪些字段")

        session.liveActivityText = nil
        XCTAssertEqual(IslandPeekCoordinator.compactActivityLabel(session), "Bash")

        session.currentTool = "mcp__subcast__list_shows"
        XCTAssertEqual(IslandPeekCoordinator.compactActivityLabel(session), "list_shows")

        session.status = .thinking
        XCTAssertEqual(IslandPeekCoordinator.compactActivityLabel(session), "思考中")
    }

    func testActivityTailStartingInsideUTF8Scalar() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let last = Data("\r\n{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":\"正在检查\"}}\r\n".utf8)
        var data = Data("中".utf8)
        data.append(Data(repeating: 32, count: 65_536 - last.count - 2))
        data.append(last)
        try data.write(to: url)
        XCTAssertEqual(TranscriptTailReader().readLatestAssistantActivity(path: url.path), "正在检查")
    }

    func testExtractLatestAssistantActivityClaudeTurnsAndToolResults() {
        let transcript = """
        {"type":"user","message":{"role":"user","content":"上一轮的问题"}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"上一轮的回答"}]}}
        {"type":"user","message":{"role":"user","content":"检查候选库"}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"先看候选库每行带哪些字段："}]}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","name":"Bash","input":{"command":"head -n 5"}}]}}
        {"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"1","content":"ok"}]}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"thinking","thinking":"我先解析候选库的整份名单，检查行数和重复项。"}]}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","name":"Bash","input":{"command":"python3 parse.py"}}]}}
        """
        XCTAssertEqual(
            TranscriptTailReader.extractLatestAssistantActivity(from: transcript),
            "我先解析候选库的整份名单，检查行数和重复项。"
        )

        // When a brand-new user turn starts before any assistant output, stop at turn boundary -> nil.
        let freshTurn = transcript + "\n" + #"{"type":"user","message":{"role":"user","content":"下一轮新任务"}}"#
        XCTAssertNil(TranscriptTailReader.extractLatestAssistantActivity(from: freshTurn))
    }

    func testExtractLatestAssistantActivityCodexAndAGY() {
        let codex = """
        {"type":"event_msg","payload":{"type":"user_message","message":"跑一下 CI"}}
        {"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"**CI 复跑已开始**，生成目录仍卡在名单读取。"}]}}
        {"type":"response_item","payload":{"type":"custom_tool_call","name":"exec_command"}}
        """
        XCTAssertEqual(
            TranscriptTailReader.extractLatestAssistantActivity(from: codex),
            "CI 复跑已开始，生成目录仍卡在名单读取。"
        )

        let agyFocus = """
        {"type":"USER_INPUT","content":"改一下灵动岛"}
        {"type":"PLANNER_RESPONSE","thinking":"Inspecting files","tool_calls":[{"name":"update_focus","args":{"focus":"Inspecting collapsed island status text"}}]}
        """
        XCTAssertEqual(
            TranscriptTailReader.extractLatestAssistantActivity(from: agyFocus),
            "Inspecting collapsed island status text"
        )

        let agyResponse = """
        {"type":"USER_INPUT","content":"改一下灵动岛"}
        {"type":"PLANNER_RESPONSE","response":"## 正在核对日志格式：\\n- 检查 Claude / Codex / AGY","thinking":"internal"}
        """
        XCTAssertEqual(
            TranscriptTailReader.extractLatestAssistantActivity(from: agyResponse),
            "正在核对日志格式"
        )

        let agyContent = """
        {"type":"USER_INPUT","content":"改一下灵动岛"}
        {"type":"PLANNER_RESPONSE","content":"### 正在分析 Stop 时机\\n- 检查 transcript_full.jsonl","thinking":"internal"}
        """
        XCTAssertEqual(
            TranscriptTailReader.extractLatestAssistantActivity(from: agyContent),
            "正在分析 Stop 时机"
        )
    }

    @MainActor
    func testSeenBlockingAlertDoesNotBlockRunningLiveActivity() {
        let now = Date()
        let alert = MasterAttentionItem(
            id: "card:1",
            workstreamID: "ws1",
            projectName: "demo",
            title: "需要确认",
            reason: "需要确认",
            recommendation: nil,
            severity: .decision,
            primarySessionID: "s-old",
            createdAt: now,
            agent: .claude
        )
        let running = AgentSession(
            id: "s-live",
            agent: .claude,
            status: .tool,
            source: .hook,
            cwd: "/tmp/demo",
            projectName: "demo",
            summary: nil,
            currentTool: "Bash",
            toolDetail: nil,
            modelName: nil,
            pid: nil,
            startedAt: now,
            updatedAt: now,
            lastEvent: "PreToolUse",
            errorMessage: nil,
            liveActivityText: "正在解析候选名单"
        )

        // Unseen blocking alert wins over running activity
        let unseenSignal = IslandPeekCoordinator.resolveCompactSignal(
            unseenBlocking: [alert],
            allBlocking: [alert],
            running: [running]
        )
        XCTAssertEqual(unseenSignal, .alert(severity: .decision, count: 1, agent: .claude, label: "确认"))

        // Once seen/closed, running session's live output is shown instead of staying stuck on 待确认
        let seenWithRunning = IslandPeekCoordinator.resolveCompactSignal(
            unseenBlocking: [],
            allBlocking: [alert],
            running: [running]
        )
        XCTAssertEqual(seenWithRunning, .activity(running: 1, agent: .claude, agents: [.claude], label: "正在解析候选名单"))

        // Multiple active providers are collected in canonical order without duplicates for smooth color cycling.
        let codex = AgentSession(
            id: "s-codex",
            agent: .codex,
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
            updatedAt: now.addingTimeInterval(2),
            lastEvent: nil,
            errorMessage: nil,
            liveActivityText: "Codex 正在测试"
        )
        let agy = AgentSession(
            id: "s-agy",
            agent: .agy,
            status: .tool,
            source: .hook,
            cwd: "/tmp/demo",
            projectName: "demo",
            summary: nil,
            currentTool: "run_command",
            toolDetail: nil,
            modelName: nil,
            pid: nil,
            startedAt: now,
            updatedAt: now.addingTimeInterval(3),
            lastEvent: nil,
            errorMessage: nil,
            liveActivityText: "AGY 正在构建"
        )
        let allThree = IslandPeekCoordinator.resolveCompactSignal(
            unseenBlocking: [],
            allBlocking: [],
            running: [agy, codex, running, running]
        )
        XCTAssertEqual(
            allThree,
            .activity(running: 4, agent: .agy, agents: [.claude, .codex, .agy], label: "AGY 正在构建")
        )

        // When nothing is running, seen blocking alert still reminds in the collapsed wings
        let seenWhenIdle = IslandPeekCoordinator.resolveCompactSignal(
            unseenBlocking: [],
            allBlocking: [alert],
            running: []
        )
        XCTAssertEqual(seenWhenIdle, .alert(severity: .decision, count: 1, agent: .claude, label: "确认"))
    }

    private func makeTestAttentionItem(id: String = "decision:test") -> MasterAttentionItem {
        MasterAttentionItem(
            id: id,
            workstreamID: "ws-1",
            projectName: "demo",
            title: "需要确认",
            reason: "请确认是否继续",
            recommendation: nil,
            severity: .decision,
            primarySessionID: "s1",
            createdAt: Date(),
            agent: .claude,
            hostApp: "Claude"
        )
    }

    @MainActor
    private func makeCoordinator() async throws -> (IslandPresenter, IslandPeekCoordinator, URL) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentpulse-peek-tests-\(UUID().uuidString)", isDirectory: true)
        let presenter = IslandPresenter()
        let store = StateStore()
        let engine = WorkstreamEngine(store: store, database: MasterDatabase(baseDir: tempDir))
        let coordinator = IslandPeekCoordinator(presenter: presenter, store: store, engine: engine)
        // Let initial Combine deliveries from engine.$attentionItems settle before showing a synthetic peek.
        try await Task.sleep(nanoseconds: 50_000_000)
        return (presenter, coordinator, tempDir)
    }

    @MainActor
    func testPeekAutoDismissesAfterTimeout() async throws {
        XCTAssertEqual(IslandPeekCoordinator.defaultAutoDismissDelay, 3)
        let (presenter, coordinator, tempDir) = try await makeCoordinator()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        coordinator.autoDismissDelay = 0.08
        coordinator.showPeek(makeTestAttentionItem())
        XCTAssertEqual(presenter.phase, .peek)

        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(presenter.phase, .idle)
    }

    @MainActor
    func testPeekAutoDismissPausesWhileHoveringAndResumesOnExit() async throws {
        let (presenter, coordinator, tempDir) = try await makeCoordinator()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        coordinator.autoDismissDelay = 0.08
        presenter.isHovering = true
        coordinator.showPeek(makeTestAttentionItem())
        XCTAssertEqual(presenter.phase, .peek)

        try await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertEqual(presenter.phase, .peek)

        presenter.isHovering = false
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(presenter.phase, .idle)
    }

    @MainActor
    func testPeekAutoDismissPausesWhilePanelIsKeyAndResumesOnResign() async throws {
        let (presenter, coordinator, tempDir) = try await makeCoordinator()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var isKey = true
        coordinator.isPanelKey = { isKey }
        coordinator.autoDismissDelay = 0.08
        coordinator.showPeek(makeTestAttentionItem())
        XCTAssertEqual(presenter.phase, .peek)

        try await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertEqual(presenter.phase, .peek)

        isKey = false
        coordinator.interactionChanged()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(presenter.phase, .idle)
    }

    @MainActor
    func testStopPeekUsesSettleWindowFromEventCreatedAtWithoutDoubleDelay() async throws {
        XCTAssertEqual(IslandPeekCoordinator.defaultStopPeekSettleDelay, 1.5)
        let (_, coordinator, tempDir) = try await makeCoordinator()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let awaiting = MasterAttentionItem(
            id: "gate:g1",
            workstreamID: "ws-1",
            projectName: "agent-pulse",
            title: "AGY 停下来向你确认",
            reason: "AGY 停下来向你确认",
            recommendation: nil,
            severity: .decision,
            primarySessionID: "agy-1",
            createdAt: t0,
            eventCreatedAt: t0,
            agent: .agy,
            isAwaitingMaster: true
        )
        XCTAssertEqual(coordinator.settleDelay(for: awaiting, now: t0), 1.5, accuracy: 0.001)
        XCTAssertEqual(coordinator.settleDelay(for: awaiting, now: t0.addingTimeInterval(0.6)), 0.9, accuracy: 0.001)

        // When Master replaces the provisional item 0.8s later, remaining delay is measured from eventCreatedAt.
        let cardEarly = MasterAttentionItem(
            id: "card:c1",
            workstreamID: "ws-1",
            projectName: "agent-pulse",
            title: "确认方案",
            reason: "确认方案",
            recommendation: nil,
            severity: .decision,
            primarySessionID: "agy-1",
            createdAt: t0.addingTimeInterval(0.8),
            eventCreatedAt: t0,
            agent: .agy,
            cardID: "c1",
            supersedesID: "gate:g1"
        )
        XCTAssertEqual(coordinator.settleDelay(for: cardEarly, now: t0.addingTimeInterval(0.8)), 0.7, accuracy: 0.001)

        // Once the settle window has already elapsed while Master ran, pop immediately.
        XCTAssertEqual(coordinator.settleDelay(for: cardEarly, now: t0.addingTimeInterval(3.0)), 0, accuracy: 0.001)

        // Non-Stop waiting items keep their severity settleDelay (2.5s).
        let waiting = MasterAttentionItem(
            id: "decision:s1",
            workstreamID: "ws-1",
            projectName: "agent-pulse",
            title: "等待确认",
            reason: "等待确认",
            recommendation: nil,
            severity: .decision,
            primarySessionID: "s1",
            createdAt: t0,
            agent: .claude
        )
        XCTAssertEqual(coordinator.settleDelay(for: waiting, now: t0.addingTimeInterval(2.0)), 2.5, accuracy: 0.001)
    }

    // MARK: - Pop first, add the options later

    @MainActor
    private func makeStopped(_ text: String = "改好了，测试全部通过。") async throws -> (IslandPresenter, IslandPeekCoordinator, WorkstreamEngine) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agentpulse-pop-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let store = StateStore(startMonitoring: false)
        let engine = WorkstreamEngine(store: store, database: MasterDatabase(baseDir: folder))
        let presenter = IslandPresenter()
        let coordinator = IslandPeekCoordinator(presenter: presenter, store: store, engine: engine)
        coordinator.stopPeekSettleDelay = 0.02
        coordinator.autoDismissDelay = 0.1
        try await pause(0.05)
        let event = TriageEngine.LiveSessionEvent(gateID: "stop", agent: .claude, eventKind: "stop", sessionID: "claude-stop", cwd: "/tmp",
            projectName: "demo", userPrompt: nil, lastAssistantMessage: text, questionJSON: nil, errorMessage: nil, transcriptPath: nil,
            terminationReason: nil, createdAt: Date(), sourceExcerpt: text, holdsBlockingGate: false)
        engine.beginAwaitingMaster(event, workstreamID: nil)
        return (presenter, coordinator, engine)
    }

    private func pause(_ seconds: Double) async throws { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    @MainActor
    private func decide(_ engine: WorkstreamEngine, _ fields: String) throws {
        let json = #"{"kind":"control","token":"","command":"handle_session_event","gateId":"stop",\#(fields)}"#
        _ = engine.handleControlRequest(try JSONDecoder().decode(MasterControlRequest.self, from: Data(json.utf8)))
    }
    private let options = #""decision":"propose_or_auto","headline":"要提交吗？","options":[{"label":"提交","kind":"reply","requiredLevel":4}]"#

    @MainActor
    func testStopWithoutAQuestionPopsBeforeMasterAndGetsItsOptionsInPlace() async throws {
        let (presenter, coordinator, engine) = try await makeStopped()
        try await pause(0.25)
        XCTAssertEqual(presenter.phase, .peek, "It stays open past the usual delay while Master is reading")
        XCTAssertEqual(presenter.peekItem?.isTentative, true)
        XCTAssertTrue(presenter.peekItem?.peekActionOptions.isEmpty == true)
        XCTAssertTrue(engine.blockingAttention.isEmpty, "Not a decision yet")
        XCTAssertTrue(FocusDesk(engine: engine).queue.items.isEmpty)

        try decide(engine, options)
        try await pause(0.05)
        XCTAssertEqual(presenter.phase, .peek)
        XCTAssertEqual(presenter.peekItem?.peekActionOptions.map(\.label), ["提交"])
        XCTAssertEqual(engine.blockingAttention.count, 1)
        try await pause(0.3)
        XCTAssertEqual(presenter.phase, .idle)
        withExtendedLifetime(coordinator) {}
    }

    @MainActor
    func testFinishedTurnClosesQuietlyUnlessTheUserIsUsingIt() async throws {
        for typing in [false, true] {
            let (presenter, coordinator, engine) = try await makeStopped()
            var isKey = typing
            coordinator.isPanelKey = { isKey }
            try await pause(0.1)
            XCTAssertEqual(presenter.phase, .peek)
            try decide(engine, #""decision":"silent_done""#)
            try await pause(0.6)
            XCTAssertTrue(engine.attentionItems.isEmpty)
            XCTAssertTrue(engine.feedItems.isEmpty)
            guard typing else {
                XCTAssertEqual(presenter.phase, .idle)
                continue
            }
            XCTAssertEqual(presenter.phase, .peek)
            let item = try XCTUnwrap(presenter.peekItem)
            XCTAssertTrue(item.isSettled && !item.isAwaitingMaster && item.acceptsReply)
            isKey = false
            coordinator.interactionChanged()
            try await pause(0.3)
            XCTAssertEqual(presenter.phase, .idle)
        }
    }

    @MainActor
    func testLateOptionsPopOnceMoreOnlyWhenThePopupTimedOut() async throws {
        for closes in [false, true] {
            let (presenter, coordinator, engine) = try await makeStopped()
            coordinator.awaitingDismissDelay = 0.1
            try await pause(0.06)
            if closes { coordinator.perform(.close, on: try XCTUnwrap(presenter.peekItem)) }
            try await pause(0.3)
            XCTAssertEqual(presenter.phase, .idle)
            coordinator.autoDismissDelay = 5
            try decide(engine, options)
            try await pause(0.8)
            XCTAssertEqual(presenter.phase, closes ? .idle : .peek)
            XCTAssertEqual(engine.blockingAttention.count, 1, "It waits in the queue either way")
        }
    }
}
