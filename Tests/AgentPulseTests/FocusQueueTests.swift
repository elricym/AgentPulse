import XCTest
@testable import AgentPulse

final class FocusQueueTests: XCTestCase {
    private func card(_ id: String, state: MasterCardState = .pending, label: String? = nil,
                      options: [MasterActionOption] = []) -> MasterDecisionCard {
        MasterDecisionCard(id: id, createdAt: .distantPast, updatedAt: .distantPast, projectName: "test", eventKind: "stop",
                           headline: id, state: state, options: options, chosenOptionLabel: label)
    }
    private func item(_ id: String, replaces: String? = nil, sending: Bool = false) -> FocusItem {
        FocusItem(id: id, replaces: replaces, card: card(id), sending: sending)
    }
    private func choice(_ id: String, text: String, typed: Bool) -> FocusChoice {
        FocusChoice(id: id, itemID: id, title: id, projectName: "test", agent: .claude, label: text, text: text, isTyped: typed, date: Date())
    }

    func testNewQuestionsDoNotMoveTheOneOnScreen() {
        var queue = FocusQueue()
        queue.sync([item("a"), item("b")])
        queue.show("b")
        queue.sync([item("new"), item("a"), item("b")])
        XCTAssertEqual(queue.current?.id, "b")
        XCTAssertEqual(queue.items.map(\.id), ["a", "b", "new"])
        XCTAssertEqual(queue.steps, [.waiting, .current, .waiting])
    }

    func testAnsweredQuestionHandsItsPlaceToTheNext() {
        var queue = FocusQueue()
        queue.sync([item("a"), item("b"), item("c")])
        queue.show("b")
        queue.record(choice("b", text: "go", typed: false), advance: true)
        queue.sync([item("a"), item("c")])
        XCTAssertEqual(queue.current?.id, "c")
        XCTAssertEqual(queue.steps, [.waiting, .past, .current])
        XCTAssertEqual(queue.remaining, 2)
    }

    func testLaterKeepsTheQuestionOpenAndCanBeUndone() {
        var queue = FocusQueue()
        queue.sync([item("a"), item("b")])
        queue.drafts["a"] = "half a reply"
        queue.snooze("a")
        XCTAssertEqual(queue.current?.id, "b")
        XCTAssertEqual(queue.remaining, 2)
        XCTAssertTrue(queue.choices.isEmpty)
        queue.sync([item("a"), item("b")])
        XCTAssertEqual(queue.snoozed.map(\.id), ["a"], "A refresh must not bring it back")
        queue.undoSnooze()
        XCTAssertEqual(queue.current?.id, "a")
        XCTAssertEqual(queue.drafts["a"], "half a reply")
        XCTAssertTrue(queue.snoozed.isEmpty)
    }

    func testCardTakesOverFromTheProvisionalQuestion() {
        var queue = FocusQueue()
        queue.sync([item("gate"), item("b")])
        queue.drafts["gate"] = "typed early"
        queue.sync([item("b"), item("card", replaces: "gate")])
        XCTAssertEqual(queue.current?.id, "card")
        XCTAssertEqual(queue.drafts, ["card": "typed early"])
        XCTAssertEqual(queue.round, ["card", "b"])

        queue.snooze("b")
        queue.sync([item("card"), item("late", replaces: "b")])
        XCTAssertEqual(queue.snoozed.map(\.id), ["late"], "Pulse finishing its reading must not reopen it")
    }

    func testFailedSendBringsTheQuestionAndTextBack() {
        for advance in [false, true] {
            var queue = FocusQueue()
            queue.sync([item("a"), item("b")])
            queue.record(choice("a", text: "my words", typed: true), advance: advance)
            queue.sync([item("a", sending: true), item("b")])
            XCTAssertEqual(queue.remaining, 1)
            XCTAssertNil(queue.drafts["a"])
            queue.sync([item("a"), item("b")])
            XCTAssertTrue(queue.choices.isEmpty)
            XCTAssertEqual(queue.drafts["a"], "my words")
            XCTAssertEqual(queue.page, .decide)
            XCTAssertEqual(queue.current?.id, advance ? "b" : "a")
        }
    }

    func testOnlyAnswersAreOfferedAsChoices() {
        let reply = MasterActionOption(id: "1", label: "继续", kind: .reply)
        let focus = MasterActionOption(id: "2", label: "看窗口", kind: .focus)
        let dismiss = MasterActionOption(id: "3", label: "忽略", kind: .dismiss)
        let full = FocusItem(id: "a", card: card("a", options: [focus, dismiss, reply]))
        XCTAssertEqual(full.options, [reply])
        XCTAssertEqual(full.dismissal, dismiss)
        let bare = FocusItem(id: "b", card: card("b", options: [focus, dismiss]))
        XCTAssertTrue(bare.options.isEmpty, "Leaving it alone is offered for every question")
        XCTAssertEqual(bare.dismissal, dismiss)
    }

    func testReceiptsClaimOnlyWhatIsKnown() {
        func receipt(_ label: String?, state: MasterCardState = .resolved, sending: Bool = false, problem: String? = nil) -> CardReceipt {
            CardReceipt(card: card("a", state: state, label: label), sending: sending, problem: problem)
        }
        XCTAssertEqual(receipt("已发送 · 继续"), .delivered)
        XCTAssertEqual(receipt("已回复：继续"), .delivered)
        XCTAssertEqual(receipt("T3 已排队 · 继续"), .queued)
        XCTAssertEqual(receipt("已发送 · 继续", sending: true), .sending)
        XCTAssertEqual(receipt(nil, state: .expired), .expired)
        XCTAssertEqual(receipt("已发送 · 继续", problem: "断开"), .failed("断开"))
        guard case .failed = receipt("已复制（请 ⌘V 发送）") else { return XCTFail("The clipboard is not the conversation") }
        guard case .closed = receipt("忽略") else { return XCTFail("Nothing was sent") }
    }

    func testKeysStayWithWhoeverIsTyping() {
        XCTAssertEqual(FocusKey.read(characters: "1", keyCode: 18), .choose(0))
        XCTAssertEqual(FocusKey.read(characters: "0", keyCode: 29), .ignore)
        XCTAssertNil(FocusKey.read(characters: "0", keyCode: 29, isEditing: true))
        XCTAssertNil(FocusKey.read(characters: "0", keyCode: 29, page: .result("a")))
        XCTAssertEqual(FocusKey.read(characters: "R", keyCode: 15), .reply)
        XCTAssertEqual(FocusKey.read(characters: "s", keyCode: 1), .snooze)
        XCTAssertEqual(FocusKey.read(characters: "·", keyCode: 50), .openWindow, "A Chinese input source")
        XCTAssertNil(FocusKey.read(characters: "1", keyCode: 18, isEditing: true))
        XCTAssertNil(FocusKey.read(characters: "1", keyCode: 18, isRepeat: true))
        XCTAssertNil(FocusKey.read(characters: "1", keyCode: 18, modifiers: .command))
        XCTAssertNil(FocusKey.read(characters: nil, keyCode: 53, isEditing: true, isComposing: true), "Esc cancels the composition first")
        XCTAssertEqual(FocusKey.read(characters: nil, keyCode: 53, isEditing: true), .back)
        XCTAssertNil(FocusKey.read(characters: "1", keyCode: 18, page: .result("a")), "The result page has no choices")
        XCTAssertEqual(FocusKey.read(characters: "\r", keyCode: 36, page: .result("a")), .next)
        XCTAssertNil(FocusKey.read(characters: "\r", keyCode: 36))
    }

    func testFactsNeedTheirNumbersInTheConversation() {
        let source = "第 2 页的标题分开了，整包从 1,800 KB 降到 1100 KB。"
        let rows = [CardFacts.Row(label: "第 2 页", value: "标题分开了"), .init(label: "体积", value: "1800 KB 降到 1100 KB"),
                    .init(label: "第 4 页", value: "没有转义"), .init(label: "测试", value: "尚未运行"), .init(label: " ", value: "空")]
        XCTAssertEqual(CardFacts.grounded(title: " 结果 ", rows: rows, in: source)?.rows.map(\.label), ["第 2 页", "体积", "测试"])
        XCTAssertEqual(CardFacts.grounded(title: " 结果 ", rows: rows, in: source)?.title, "结果")
        XCTAssertNil(CardFacts.grounded(title: "结果", rows: [.init(label: "耗时", value: "3 秒")], in: source))
    }

    func testTitleUsesTheQuestionTheAgentAsked() {
        XCTAssertEqual(TriageEngine.lastQuestion(in: "改好了。**要我运行测试吗？**"), "要我运行测试吗？")
        XCTAssertEqual(TriageEngine.lastQuestion(in: "先选哪个？\n- 要不要顺便提交？\n谢谢"), "要不要顺便提交？")
        XCTAssertNil(TriageEngine.lastQuestion(in: "全部完成。"))
        XCTAssertNil(TriageEngine.lastQuestion(in: String(repeating: "很长", count: 40) + "？"))
    }

    func testCardsSavedByAnEarlierVersionStillOpen() throws {
        let old = #"{"id":"c","createdAt":0,"updatedAt":0,"projectName":"p","eventKind":"stop","headline":"h","state":"pending","canRevert":false,"options":[{"id":"1","label":"继续执行","kind":"reply","isRecommended":true,"requiredLevel":0,"rationale":"改动小"}]}"#
        let card = try JSONDecoder().decode(MasterDecisionCard.self, from: Data(old.utf8))
        XCTAssertNil(card.facts)
        XCTAssertNil(card.userPrompt)
        XCTAssertEqual(card.options[0].supportingText(fallback: ""), "改动小")
        var option = card.options[0]
        option.effect = "只改本地文件，不提交"
        XCTAssertEqual(option.supportingText(fallback: ""), "只改本地文件，不提交")
    }

    @MainActor
    func testAskingPulseCannotRunAnyCommand() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agentpulse-ask-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = WorkstreamEngine(store: StateStore(), database: MasterDatabase(baseDir: folder), isolatedDemo: true)
        func send(_ command: String) throws -> MasterControlResponse {
            let json = #"{"kind":"control","token":"","command":"\#(command)","memoryNote":"asked, not told"}"#
            return engine.handleControlRequest(try JSONDecoder().decode(MasterControlRequest.self, from: Data(json.utf8)), fromChat: true)
        }
        func memory() -> String { (try? String(contentsOf: folder.appendingPathComponent("MEMORY.md"), encoding: .utf8)) ?? "" }

        engine.currentTurnIsQuestion = true
        for command in ["reply_session", "REPLY_SESSION", "spawn_task", "focus_session", "update_policy", "update_workstream", "save_memory", "handle_session_event", "anything_new"] {
            XCTAssertEqual(try send(command).status, "denied", command)
        }
        XCTAssertTrue(try send("get_state").ok)
        XCTAssertFalse(memory().contains("asked, not told"))

        engine.currentTurnIsQuestion = false
        XCTAssertTrue(try send("save_memory").ok)
        XCTAssertTrue(memory().contains("asked, not told"))
    }

    @MainActor
    func testAnOptionCopiedByMasterIsSentAsWritten() throws {
        let (engine, _) = demo()
        let json = #"{"kind":"control","token":"","command":"handle_session_event","sessionId":"claude-copied","decision":"propose_or_auto","headline":"先做哪个？","options":[{"label":"1. **标签页改造**","kind":"reply","requiredLevel":4},{"label":"2. pi 作为可选后端","kind":"reply","requiredLevel":4}]}"#
        let response = engine.handleControlRequest(try JSONDecoder().decode(MasterControlRequest.self, from: Data(json.utf8)))
        let card = try XCTUnwrap(engine.feedItems.first { $0.id == response.approvalId })
        XCTAssertEqual(card.options.map(\.displayAction), ["1. 标签页改造", "2. pi 作为可选后端"])
        XCTAssertEqual(card.options.map { $0.instruction(fallback: $0.label) }, card.options.map(\.label))
        XCTAssertEqual(card.options.map { $0.supportingText(fallback: "备用") }, ["", ""])
        XCTAssertEqual(card.options.map(\.rationale), [nil, nil])
    }

    @MainActor
    private func demo() -> (WorkstreamEngine, FocusDesk) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agentpulse-close-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let engine = WorkstreamEngine(store: StateStore(startMonitoring: false), database: MasterDatabase(baseDir: folder), isolatedDemo: true)
        return (engine, FocusDesk(engine: engine))
    }

    @MainActor
    func testLeavingItAloneClosesTheQuestionAndMovesOn() throws {
        let (engine, desk) = demo()
        desk.advancesAfterChoice = false
        let first = try XCTUnwrap(desk.queue.current?.id)
        desk.queue.drafts[first] = "half a reply"
        XCTAssertTrue(desk.perform(.ignore))
        let card = try XCTUnwrap(engine.feedItems.first { $0.id == first })
        XCTAssertEqual(card.state, .resolved)
        XCTAssertEqual(card.chosenOptionLabel, "不处理")
        XCTAssertFalse(engine.attentionItems.contains { $0.cardID == first })
        XCTAssertNotEqual(desk.queue.current?.id, first)
        XCTAssertEqual(desk.queue.page, .decide)
        let choice = try XCTUnwrap(desk.queue.choices.last)
        XCTAssertEqual(choice.text, "", "Nothing was sent")
        XCTAssertEqual(choice.unsent, "half a reply")
        XCTAssertEqual(desk.receipt(for: choice), .closed("已处理"))
    }

    @MainActor
    func testOpeningTheWindowSettlesOnlyWhenThereIsOne() throws {
        let (engine, desk) = demo()
        let first = try XCTUnwrap(desk.queue.current?.id)
        desk.queue.drafts[first] = "half a reply"
        engine.raiseWindow = { _ in false }
        _ = desk.perform(.openWindow)
        XCTAssertEqual(engine.feedItems.first { $0.id == first }?.state, .pending)
        XCTAssertEqual(desk.queue.current?.id, first)
        XCTAssertEqual(desk.queue.drafts[first], "half a reply")
        XCTAssertNotNil(desk.problem)

        engine.raiseWindow = { _ in true }
        _ = desk.perform(.openWindow)
        XCTAssertEqual(engine.feedItems.first { $0.id == first }?.chosenOptionLabel, "已打开原窗口")
        XCTAssertNotEqual(desk.queue.current?.id, first)

        // The popup goes the same way.
        let next = try XCTUnwrap(engine.attentionItems.first { $0.cardID != nil })
        engine.focus(attention: next)
        XCTAssertEqual(engine.feedItems.first { $0.id == next.cardID }?.state, .resolved)
    }

    @MainActor
    func testAClosedQuestionDoesNotComeBackWithALateVerdict() throws {
        for opens in [false, true] {
            let (engine, _) = demo()
            engine.raiseWindow = { _ in true }
            let event = TriageEngine.LiveSessionEvent(gateID: "late", agent: .claude, eventKind: "question", sessionID: "claude-late", cwd: "/tmp",
                projectName: "late", userPrompt: nil, lastAssistantMessage: "继续吗？", questionJSON: nil, errorMessage: nil, transcriptPath: nil,
                terminationReason: nil, createdAt: Date(), sourceExcerpt: "继续吗？", holdsBlockingGate: false)
            engine.beginAwaitingMaster(event, workstreamID: nil)
            let item = try XCTUnwrap(engine.attentionItems.first { $0.isAwaitingMaster })
            if opens { engine.focus(attention: item) } else { engine.acknowledgeAttention(item) }
            let json = #"{"kind":"control","token":"","command":"handle_session_event","gateId":"late","decision":"propose_or_auto","headline":"还要继续吗？"}"#
            _ = engine.handleControlRequest(try JSONDecoder().decode(MasterControlRequest.self, from: Data(json.utf8)))
            engine.beginAwaitingMaster(event, workstreamID: nil)
            let cards = engine.feedItems.filter { $0.sessionID == "claude-late" }
            XCTAssertEqual(cards.map(\.state), [.resolved])
            XCTAssertEqual(cards.first?.chosenOptionLabel, opens ? "已打开原窗口" : "不处理")
            XCTAssertFalse(engine.attentionItems.contains { $0.primarySessionID == "claude-late" })
        }
    }
}
