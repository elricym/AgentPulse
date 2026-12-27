import XCTest

final class Flow: XCTestCase {
  private func launch(_ more: [String] = [], voice: String? = nil) throws -> XCUIApplication {
    continueAfterFailure = false
    let url = try XCTUnwrap(ProcessInfo.processInfo.environment["PULSE_LAB_URL"])
    XCTAssertTrue(url.hasPrefix("http://127.0.0.1:"))
    let app = XCUIApplication()
    app.launchEnvironment["PULSE_LAB_URL"] = url
    if let voice { app.launchEnvironment["PULSE_LAB_VOICE"] = voice }
    // Questions set aside and drafts outlive the app. Start without those of an earlier run.
    app.launchArguments = ["-notes", "{}", "-drafts", "<>", "-questions", "{}"] + more
    app.launch()
    return app
  }

  private func capture(_ app: XCUIApplication, _ name: String) {
    let shot = XCTAttachment(screenshot: app.screenshot())
    shot.name = name
    shot.lifetime = .keepAlways
    add(shot)
  }

  /// The button for a new task is always there, and works once a Mac answers.
  private func waitForMac(_ app: XCUIApplication, _ timeout: TimeInterval) {
    XCTAssertTrue(app.buttons["new"].wait(for: \.isEnabled, toEqual: true, timeout: timeout))
  }
  private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: id).firstMatch
  }
  /// Pages next to the visible one stay in the tree. Take the one the user can touch.
  private func onScreen(_ app: XCUIApplication, _ id: String) throws -> XCUIElement {
    let matches = app.descendants(matching: .any).matching(identifier: id)
    XCTAssertTrue(matches.firstMatch.waitForExistence(timeout: 10))
    return try XCTUnwrap(matches.allElementsBoundByIndex.first { $0.isHittable }, id)
  }

  /// Chooses who gets the words of the reply field.
  private func address(_ app: XCUIApplication, _ recipient: String) throws {
    let keyboard = app.keyboards.firstMatch, typing = keyboard.exists
    try onScreen(app, "recipient").tap()
    let item = app.buttons[recipient]
    XCTAssertTrue(item.wait(for: \.isHittable, toEqual: true, timeout: 5))
    item.tap()
    XCTAssertTrue(item.waitForNonExistence(timeout: 5))
    // A keyboard on its way out is still there at first.
    Thread.sleep(forTimeInterval: 1)
    XCTAssertEqual(keyboard.exists, typing, "Changing the recipient must not open or close the keyboard")
  }

  func testDecision() throws {
    let app = try launch()
    let option = app.buttons["复用 SQLite 加字段"]
    let position = app.staticTexts["position"]
    XCTAssertTrue(option.waitForExistence(timeout: 35))
    XCTAssertTrue(position.wait(for: \.label, toEqual: "1 / 3", timeout: 8))
    capture(app, "desktop-decision")
    // A tap only opens the full text. Leaving it must not send anything or turn the page.
    option.tap()
    let text = element(app, "choiceText")
    XCTAssertTrue(text.waitForExistence(timeout: 8))
    capture(app, "choice-preview")
    app.buttons["取消"].tap()
    XCTAssertTrue(option.wait(for: \.isHittable, toEqual: true, timeout: 8))
    XCTAssertEqual(position.label, "1 / 3")
    option.tap()
    XCTAssertTrue(text.waitForExistence(timeout: 8))
    text.tap()
    text.typeText(" EDITED ")
    capture(app, "choice-edited")
    app.buttons["confirmChoice"].tap()
    // The conversation keeps reporting its own state, so the result has its own line.
    let status = app.staticTexts.matching(identifier: "sentStatus")
      .matching(NSPredicate(format: "label == %@", "已送到会话")).firstMatch
    XCTAssertTrue(status.wait(for: \.isHittable, toEqual: true, timeout: 20))
    capture(app, "choice-sent")
    XCTAssertTrue(position.wait(for: \.label, toEqual: "1 / 2", timeout: 8))
    XCTAssertFalse(option.exists)
    app.buttons["allItems"].tap()
    let row = app.buttons["receiptRow"]
    XCTAssertTrue(row.waitForExistence(timeout: 8))
    capture(app, "all-items")
    row.tap()
    let sent = app.staticTexts["sentText"]
    XCTAssertTrue(sent.waitForExistence(timeout: 8))
    XCTAssertTrue(sent.label.contains("EDITED"))
    XCTAssertEqual(app.staticTexts["receiptStatus"].label, "已送到会话")
    capture(app, "receipt")
    app.buttons["查看会话记录"].tap()
    XCTAssertTrue(app.navigationBars["会话记录"].waitForExistence(timeout: 8))
    XCTAssertTrue(app.staticTexts["historyBody"].firstMatch.exists)
    capture(app, "history")
  }

  /// Paging, setting aside, asking Pulse and drafting. None of it may answer a question.
  func testQueue() throws {
    let app = try launch()
    let position = app.staticTexts["position"]
    XCTAssertTrue(app.buttons["复用 SQLite 加字段"].waitForExistence(timeout: 35))
    XCTAssertTrue(position.wait(for: \.label, toEqual: "1 / 3", timeout: 8))
    // A long text scrolls to its end first. The next swipe turns the page.
    let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
    middle.press(forDuration: 0.05, thenDragTo: top)
    XCTAssertEqual(position.label, "1 / 3", "The first swipe skipped the rest of the text")
    capture(app, "long-text")
    for _ in 0..<8 where position.label == "1 / 3" { app.swipeUp() }
    XCTAssertEqual(position.label, "2 / 3")
    capture(app, "second-page")
    app.buttons["上一件"].tap()
    XCTAssertTrue(position.wait(for: \.label, toEqual: "1 / 3", timeout: 5))

    // The Mac app itself takes a question and answers on the card, which stays open.
    try address(app, "问 Pulse（不发给会话）")
    let field = try onScreen(app, "reply")
    field.tap()
    field.typeText("WHY")
    try onScreen(app, "sendReply").tap()
    XCTAssertTrue(app.staticTexts["askedAnswer"].firstMatch.waitForExistence(timeout: 12))
    XCTAssertTrue(app.staticTexts["askedQuestion"].label.hasSuffix("WHY"))
    XCTAssertEqual(position.label, "1 / 3", "Asking must not answer")
    XCTAssertFalse(app.staticTexts["sentStatus"].exists)
    Thread.sleep(forTimeInterval: 1)
    capture(app, "asked")

    app.buttons["下一件"].tap()
    XCTAssertTrue(position.wait(for: \.label, toEqual: "2 / 3", timeout: 5))
    Thread.sleep(forTimeInterval: 1)
    try onScreen(app, "advice").tap()
    let answer = app.staticTexts["pulseAnswer"]
    XCTAssertTrue(answer.waitForExistence(timeout: 8))
    app.buttons["其他方案有什么代价？"].tap()
    capture(app, "pulse")
    app.buttons["draftAdvice"].tap()
    let reply = try onScreen(app, "reply")
    let draft = try XCTUnwrap(reply.value as? String)
    XCTAssertGreaterThan(draft.count, 8)
    XCTAssertEqual(position.label, "2 / 3", "Drafting must not answer")
    Thread.sleep(forTimeInterval: 1)
    capture(app, "draft")
    // Swiping puts the keyboard away and must not move to another question.
    // It starts above the reply field, which reaches the middle of a smaller screen.
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
      .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
    XCTAssertTrue(app.buttons["new"].waitForExistence(timeout: 5), "The keyboard stayed")
    Thread.sleep(forTimeInterval: 1)
    XCTAssertEqual(position.label, "2 / 3")
    XCTAssertEqual(try onScreen(app, "question").label, "导出预览有两处问题，修完要提交吗？")

    let clock = app.buttons.matching(identifier: "later").allElementsBoundByIndex.first { $0.isHittable }
    try XCTUnwrap(clock, "The clock did not come back").tap()
    let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
    if alert.waitForExistence(timeout: 4) { alert.buttons.element(boundBy: 1).tap() }
    XCTAssertTrue(position.wait(for: \.label, toEqual: "2 / 2", timeout: 8))
    capture(app, "set-aside")
    app.buttons["allItems"].tap()
    let back = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "取回")).firstMatch
    XCTAssertTrue(back.waitForExistence(timeout: 8))
    capture(app, "all-items-later")
    back.tap()
    XCTAssertTrue(position.wait(for: \.label, toEqual: "2 / 3", timeout: 8))
    Thread.sleep(forTimeInterval: 1)
    XCTAssertTrue((try onScreen(app, "reply").value as? String)?.hasPrefix(draft) == true, "The draft was lost")

    app.buttons["设备"].tap()
    capture(app, "devices")
    app.buttons["English"].tap()
    XCTAssertTrue(app.buttons["Decisions"].waitForExistence(timeout: 5))
    app.buttons["Inbox"].tap()
    XCTAssertTrue(app.buttons["postRow"].firstMatch.waitForExistence(timeout: 5))
    capture(app, "inbox-english")
    app.buttons["Devices"].tap()
    app.buttons["中文"].tap()
    XCTAssertTrue(app.buttons["决策"].waitForExistence(timeout: 5))
    app.buttons["new"].tap()
    XCTAssertTrue(app.textViews["prompt"].waitForExistence(timeout: 8))
    capture(app, "new-task")
  }

  /// Every screen in English, without sending anything. Whatever is pressed has to stay reachable on any screen
  /// and at any text size, so this one also runs on a small phone and with large text.
  func testEnglish() throws {
    let app = try launch(["-agentpulse.language", "en"])
    let position = app.staticTexts["position"]
    XCTAssertTrue(position.wait(for: \.label, toEqual: "1 / 3", timeout: 40))
    capture(app, "en-decide")
    let option = app.buttons["复用 SQLite 加字段"]
    for _ in 0..<8 where !option.isHittable { app.swipeUp(velocity: .slow) }
    XCTAssertEqual(position.label, "1 / 3", "The choices must come before the next page")
    XCTAssertTrue(option.isHittable)
    capture(app, "en-choices")
    option.tap()
    XCTAssertTrue(element(app, "choiceText").waitForExistence(timeout: 8))
    capture(app, "en-confirm")
    let cancel = app.buttons["Cancel"]
    for _ in 0..<4 where !cancel.isHittable { app.swipeUp(velocity: .slow) }
    XCTAssertTrue(app.buttons["confirmChoice"].isHittable)
    cancel.tap()
    XCTAssertTrue(option.wait(for: \.isHittable, toEqual: true, timeout: 8))
    app.buttons["allItems"].tap()
    XCTAssertTrue(app.staticTexts["All items"].waitForExistence(timeout: 8))
    capture(app, "en-all-items")
    app.buttons["Close"].tap()
    XCTAssertTrue(app.buttons["Devices"].wait(for: \.isHittable, toEqual: true, timeout: 8))
    app.buttons["Devices"].tap()
    XCTAssertTrue(app.staticTexts["Preferences"].waitForExistence(timeout: 8))
    capture(app, "en-devices")
    app.buttons["Inbox"].tap()
    XCTAssertTrue(app.buttons["postRow"].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 5))
    capture(app, "en-inbox")
    app.buttons["Sessions"].tap()
    XCTAssertTrue(app.buttons["new"].isHittable)
    capture(app, "en-sessions")
    app.buttons["new"].tap()
    XCTAssertTrue(app.textViews["prompt"].waitForExistence(timeout: 8))
    capture(app, "en-new-task")
  }

  /// The Mac side is desktop.py: it refuses, then accepts without delivering, then disappears.
  func testOutcomes() throws {
    guard ProcessInfo.processInfo.environment["PULSE_LAB_EXPECTED"] == "outcomes" else {
      throw XCTSkip("Run PULSE_ONLY_TEST=testOutcomes bash Mobile/pulse.sh verify")
    }
    let app = try launch()
    let position = app.staticTexts["position"]
    func choose(_ option: String) {
      XCTAssertTrue(app.buttons[option].waitForExistence(timeout: 35))
      app.buttons[option].tap()
      XCTAssertTrue(app.buttons["confirmChoice"].waitForExistence(timeout: 8))
      app.buttons["confirmChoice"].tap()
    }
    func status(_ text: String, timeout: TimeInterval) -> Bool {
      app.staticTexts.matching(identifier: "sentStatus")
        .matching(NSPredicate(format: "label == %@", text)).firstMatch.waitForExistence(timeout: timeout)
    }
    XCTAssertTrue(position.waitForExistence(timeout: 35))
    XCTAssertEqual(position.label, "1 / 2")
    app.buttons["Inbox"].tap()
    let rows = app.buttons.matching(identifier: "postRow")
    XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
    XCTAssertEqual(rows.count, 2, "Each question has its own row")
    app.buttons["决策"].tap()
    XCTAssertTrue(position.wait(for: \.label, toEqual: "1 / 2", timeout: 5))

    // This Mac says nothing about questions for Pulse, so it cannot take any.
    try onScreen(app, "recipient").tap()
    let old = app.buttons["问 Pulse（要先更新 Mac 上的 Agent Pulse）"]
    XCTAssertTrue(old.waitForExistence(timeout: 5))
    XCTAssertFalse(old.isEnabled)
    capture(app, "older-mac")
    app.buttons["回复 Claude"].tap()
    XCTAssertTrue(old.waitForNonExistence(timeout: 5))

    choose("方案甲")
    XCTAssertTrue(status("没有送到会话", timeout: 15))
    XCTAssertTrue(position.wait(for: \.label, toEqual: "2 / 2", timeout: 8), "The refused question is open again")
    capture(app, "refused")
    app.staticTexts["sentStatus"].tap()
    XCTAssertTrue(app.buttons["重新编辑"].waitForExistence(timeout: 8))
    capture(app, "refused-receipt")
    app.buttons["重新编辑"].tap()
    XCTAssertTrue(position.wait(for: \.label, toEqual: "1 / 2", timeout: 8))
    XCTAssertEqual(try onScreen(app, "reply").value as? String, "请用方案甲。")

    app.buttons["下一件"].tap()
    choose("方案乙")
    XCTAssertTrue(status("Mac 已收到，正在投递…", timeout: 15))
    XCTAssertTrue(position.wait(for: \.label, toEqual: "1 / 1", timeout: 8))
    XCTAssertTrue(status("送达未确认，请勿重复发送", timeout: 40))
    XCTAssertTrue(position.wait(for: \.label, toEqual: "1 / 2", timeout: 8), "Nobody knows, so it stays open")
    capture(app, "unconfirmed")
    app.staticTexts["sentStatus"].tap()
    XCTAssertTrue(app.staticTexts["receiptStatus"].waitForExistence(timeout: 8))
    XCTAssertFalse(app.buttons["重新编辑"].exists, "Sending again could repeat it")
    capture(app, "unconfirmed-receipt")
    app.buttons["关闭"].tap()

    try onScreen(app, "sendReply").tap()
    XCTAssertTrue(status("送达未确认，请勿重复发送", timeout: 60))
    XCTAssertTrue(element(app, "offline").waitForExistence(timeout: 60))
    // The page turned when it was sent. The question and its text are back where they were.
    app.buttons["上一件"].tap()
    XCTAssertTrue(position.wait(for: \.label, toEqual: "1 / 2", timeout: 8))
    XCTAssertEqual(try onScreen(app, "reply").value as? String, "请用方案甲。")
    XCTAssertFalse(try onScreen(app, "sendReply").isEnabled)
    capture(app, "offline")
  }

  /// Asking Pulse about a card. The Mac side is desktop.py: it answers, refuses, keeps quiet and then disappears.
  func testAsk() throws {
    guard ProcessInfo.processInfo.environment["PULSE_LAB_EXPECTED"] == "ask" else {
      throw XCTSkip("Run PULSE_ONLY_TEST=testAsk bash Mobile/pulse.sh verify")
    }
    let app = try launch()
    let position = app.staticTexts["position"], pulse = "问 Pulse（不发给会话）", session = "回复 Claude"
    let note = app.staticTexts["askNote"], problem = app.staticTexts["askProblem"], waiting = app.staticTexts["askedWaiting"]
    func field() throws -> String { try XCTUnwrap(try onScreen(app, "reply").value as? String) }
    func type(_ text: String) throws {
      let reply = try onScreen(app, "reply")
      reply.tap()
      reply.typeText(text)
    }
    func go(_ button: String, to page: String) {
      app.buttons[button].tap()
      XCTAssertTrue(position.wait(for: \.label, toEqual: page, timeout: 8))
      Thread.sleep(forTimeInterval: 1)
    }
    XCTAssertTrue(position.wait(for: \.label, toEqual: "1 / 3", timeout: 40))
    XCTAssertFalse(note.exists, "Words go to the conversation unless the user picks Pulse")
    XCTAssertEqual(try field(), "回复 Claude…")
    try onScreen(app, "recipient").tap()
    XCTAssertTrue(app.buttons[pulse].waitForExistence(timeout: 5))
    capture(app, "ask-menu")
    app.buttons[pulse].tap()
    XCTAssertTrue(note.waitForExistence(timeout: 5))
    XCTAssertEqual(note.label, "只问 Pulse，不发给会话")
    XCTAssertEqual(try field(), "问依据、代价或范围…")
    try type("会改到什么？")
    capture(app, "ask-typing")
    XCTAssertEqual(try onScreen(app, "sendReply").label, "问 Pulse")
    try onScreen(app, "sendReply").tap()

    // Taken by the Mac, which is not an answer yet. The question for the user stays open.
    XCTAssertTrue(waiting.waitForExistence(timeout: 8))
    XCTAssertTrue(app.staticTexts["askedQuestion"].label.hasSuffix("会改到什么？"))
    XCTAssertFalse(element(app, "askedAnswer").exists)
    XCTAssertTrue(app.buttons["方案甲"].wait(for: \.isHittable, toEqual: true, timeout: 5))
    XCTAssertEqual(position.label, "1 / 3")
    XCTAssertFalse(app.staticTexts["sentStatus"].exists)
    XCTAssertEqual(try field(), "问依据、代价或范围…")
    capture(app, "ask-waiting")
    // The card gets a new version together with the answer. Page, recipient and unfinished words stay.
    try type("NEXT")
    XCTAssertTrue(waiting.waitForNonExistence(timeout: 25))
    XCTAssertTrue(element(app, "askedAnswer").exists)
    XCTAssertEqual(position.label, "1 / 3")
    XCTAssertTrue(note.exists)
    XCTAssertEqual(try field(), "NEXT")
    capture(app, "ask-answered-while-typing")

    try onScreen(app, "sendReply").tap()
    XCTAssertTrue(problem.waitForExistence(timeout: 8))
    XCTAssertTrue(problem.label.contains("Pulse 正在回答其他问题"), problem.label)
    XCTAssertEqual(try field(), "NEXT", "A refused question keeps its text")
    XCTAssertEqual(app.staticTexts.matching(identifier: "askedQuestion").count, 1)
    Thread.sleep(forTimeInterval: 1)
    capture(app, "ask-refused")

    // Nothing written for Pulse may show up where the conversation is answered.
    try address(app, session)
    XCTAssertFalse(note.exists)
    XCTAssertEqual(try field(), "回复 Claude…")
    try type("REPLY")
    XCTAssertTrue(app.keyboards.firstMatch.exists)
    try address(app, pulse)
    try address(app, session)
    XCTAssertEqual(try field(), "REPLY")
    try address(app, pulse)
    XCTAssertEqual(try field(), "NEXT")
    go("下一件", to: "2 / 3")
    XCTAssertEqual(try onScreen(app, "question").label, "问题三？")
    XCTAssertFalse(element(app, "recipient").exists, "There is no card to ask about yet")
    capture(app, "ask-not-for-gates")
    go("上一件", to: "1 / 3")
    XCTAssertFalse(note.exists, "Coming back starts with the conversation")
    XCTAssertEqual(try field(), "REPLY")
    try address(app, pulse)
    XCTAssertEqual(try field(), "NEXT")
    // Drafting from the advice is about the conversation again.
    try onScreen(app, "advice").tap()
    XCTAssertTrue(app.buttons["draftAdvice"].waitForExistence(timeout: 8))
    app.buttons["draftAdvice"].tap()
    XCTAssertTrue(note.waitForNonExistence(timeout: 5))
    XCTAssertEqual(try field(), "REPLY\n请用方案甲。")
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "The new field takes over the keyboard")

    // The Mac took this one without saying so. The phone admits that, and stops when the question shows up.
    go("下一件", to: "2 / 3")
    go("下一件", to: "3 / 3")
    try address(app, pulse)
    try type("LOST")
    try onScreen(app, "sendReply").tap()
    XCTAssertTrue(problem.waitForExistence(timeout: 20))
    XCTAssertTrue(problem.label.contains("不确定"), problem.label)
    XCTAssertEqual(try field(), "LOST")
    XCTAssertFalse(element(app, "askedQuestion").exists)
    capture(app, "ask-unsure")
    XCTAssertTrue(problem.waitForNonExistence(timeout: 25))
    XCTAssertTrue(waiting.exists)
    XCTAssertEqual(try field(), "问依据、代价或范围…")

    try type("GONE")
    try onScreen(app, "sendReply").tap()
    XCTAssertTrue(problem.waitForExistence(timeout: 30))
    XCTAssertTrue(element(app, "offline").waitForExistence(timeout: 60))
    XCTAssertEqual(try field(), "GONE")
    XCTAssertFalse(try onScreen(app, "sendReply").isEnabled)
    capture(app, "ask-offline")
    go("上一件", to: "2 / 3")
    go("上一件", to: "1 / 3")
    XCTAssertFalse(app.staticTexts["sentStatus"].exists)
    XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "LEAKED")).firstMatch.exists)
  }

  /// The Mac side is desktop.py: a question, a running conversation, cards of two days and three idle conversations.
  func testInbox() throws {
    guard ProcessInfo.processInfo.environment["PULSE_LAB_EXPECTED"] == "inbox" else {
      throw XCTSkip("Run PULSE_ONLY_TEST=testInbox bash Mobile/pulse.sh verify")
    }
    let app = try launch()
    let position = app.staticTexts["position"]
    XCTAssertTrue(position.wait(for: \.label, toEqual: "1 / 1", timeout: 40))
    let dock = ["决策", "Inbox", "会话", "设备"].map { app.buttons[$0].frame.minX }
    XCTAssertEqual(dock, dock.sorted(), "Decisions comes first")

    let rows = app.buttons.matching(identifier: "postRow")
    /// The rows on screen, by the first of `names` each one mentions.
    func order(_ names: [String]) -> [String] {
      rows.allElementsBoundByIndex.filter(\.isHittable).sorted { $0.frame.minY < $1.frame.minY }
        .compactMap { row in names.first { row.label.contains($0) } }
    }
    func headings() -> [String] {
      app.descendants(matching: .any).matching(identifier: "groupHeading").allElementsBoundByIndex
        .sorted { $0.frame.minY < $1.frame.minY }.map(\.label)
    }
    app.buttons["Inbox"].tap()
    XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
    capture(app, "inbox")
    XCTAssertEqual(
      order(["问题一", "正在改登录页", "刚完成的事", "较早完成的事", "被合并的旧事", "昨天完成的事"]),
      ["问题一", "正在改登录页", "刚完成的事", "较早完成的事", "昨天完成的事"])
    let shown = headings()
    XCTAssertEqual(shown.count, 4, "\(shown)")
    for (heading, name) in zip(shown, ["待确认", "进行中", "今天", "昨天"]) { XCTAssertTrue(heading.contains(name), heading) }

    // A row opens its conversation, and the way back leads to the list.
    rows.matching(NSPredicate(format: "label CONTAINS %@", "较早完成的事")).firstMatch.tap()
    XCTAssertTrue(app.buttons["back"].waitForExistence(timeout: 5))
    XCTAssertEqual(try onScreen(app, "question").label, "整理发布说明")
    XCTAssertEqual(position.label, "4 / 5")
    capture(app, "inbox-conversation")
    app.buttons["back"].tap()
    XCTAssertTrue(rows.firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 5))
    // An open question is answered on its own page.
    rows.matching(NSPredicate(format: "label CONTAINS %@", "问题一")).firstMatch.tap()
    XCTAssertTrue(app.buttons["方案甲"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["决策"].isSelected)

    app.buttons["会话"].tap()
    XCTAssertTrue(rows.firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 5))
    capture(app, "sessions")
    XCTAssertEqual(
      order(["正在改登录页", "检查退款流程", "整理发布说明", "昨天的旧会话"]),
      ["正在改登录页", "检查退款流程", "整理发布说明", "昨天的旧会话"])
    let search = app.textFields["search"]
    search.tap()
    search.typeText("billing")
    XCTAssertTrue(app.buttons["清空搜索"].waitForExistence(timeout: 5))
    XCTAssertEqual(order(["正在改登录页", "检查退款流程", "整理发布说明", "昨天的旧会话"]), ["检查退款流程"])
    capture(app, "sessions-search")
    rows.firstMatch.tap()
    XCTAssertTrue(app.buttons["back"].waitForExistence(timeout: 5))
    XCTAssertEqual(try onScreen(app, "question").label, "检查退款流程")
    // Swiping in from the edge goes back as well, and the search is still there.
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.4))
      .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.4)))
    XCTAssertTrue(app.buttons["back"].waitForNonExistence(timeout: 5))
    XCTAssertEqual(search.value as? String, "billing")
  }

  /// The Mac writes down a recording. A file made with `say` stands in for the microphone.
  /// The lasting conversation with Pulse. A message for a session goes out only after its own button is pressed.
  func testPulse() throws {
    let app = try launch(["-pulse-draft:", ""])
    waitForMac(app, 35)
    app.buttons["会话"].tap()
    let row = element(app, "pulseRow")
    XCTAssertTrue(row.waitForExistence(timeout: 10))
    XCTAssertLessThan(row.frame.minY, element(app, "postRow").frame.minY, "Pulse comes first")
    capture(app, "pulse-row")
    row.tap()
    XCTAssertTrue(element(app, "pulseAnswer").waitForExistence(timeout: 10))
    // Quiet reports are folded, and an open question leads to Decisions.
    let reports = app.descendants(matching: .any).matching(identifier: "pulseReport")
    XCTAssertEqual(reports.count, 3)
    capture(app, "pulse-history")
    app.buttons["pulseMoreNews"].tap()
    XCTAssertTrue(reports.element(boundBy: 3).waitForExistence(timeout: 5))
    app.buttons["pulseWaiting"].tap()
    XCTAssertTrue(app.staticTexts["position"].waitForExistence(timeout: 8))
    XCTAssertTrue(app.staticTexts["登录页首屏已降到 184 KB，现在合并吗？"].exists)
    capture(app, "pulse-decide")
    app.buttons["会话"].tap()
    XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 5))
    row.tap()
    XCTAssertTrue(element(app, "pulseAnswer").waitForExistence(timeout: 10))

    let field = element(app, "pulseText"), send = app.buttons["pulseSend"]
    func say(_ text: String) {
      field.tap()
      field.typeText(text)
      send.tap()
    }
    say("tell billing")
    XCTAssertTrue(element(app, "pulseActivity").waitForExistence(timeout: 8))
    XCTAssertTrue(app.staticTexts["tell billing"].exists)
    capture(app, "pulse-thinking")
    let confirm = app.buttons["pulseDraftSend"]
    XCTAssertTrue(confirm.waitForExistence(timeout: 15))
    XCTAssertTrue(app.staticTexts["部分退款也走同一个幂等键。"].exists, "The exact words are shown")
    capture(app, "pulse-draft")
    XCTAssertTrue(confirm.wait(for: \.isEnabled, toEqual: true, timeout: 5))
    confirm.tap()
    let state = element(app, "pulseDraftState")
    XCTAssertTrue(state.waitForExistence(timeout: 10))
    XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
    capture(app, "pulse-sent")

    // A refused message is not lost, even after leaving.
    say("tell billing")
    XCTAssertTrue(element(app, "pulseNotSent").waitForExistence(timeout: 8))
    // The same words are already in the conversation. That must not count as this message having arrived.
    Thread.sleep(forTimeInterval: 5)
    XCTAssertEqual(field.value as? String, "tell billing")
    capture(app, "pulse-refused")
    app.buttons["pulseBack"].tap()
    XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 5))
    row.tap()
    XCTAssertTrue(field.waitForExistence(timeout: 5))
    XCTAssertEqual(field.value as? String, "tell billing")
    send.tap()
    XCTAssertTrue(element(app, "pulseProblem").waitForExistence(timeout: 8))
    app.buttons["重试"].tap()
    XCTAssertTrue(app.staticTexts["这次查到了。"].waitForExistence(timeout: 8))
    XCTAssertFalse(element(app, "pulseProblem").exists)
    // A rule is saved with its own button, after showing what it says.
    XCTAssertTrue(app.staticTexts["[ALLOW] 跑测试"].waitForExistence(timeout: 8))
    capture(app, "pulse-rule")
    let save = app.buttons["写入规则"]
    XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 5))
    save.tap()
    XCTAssertTrue(app.staticTexts["已写入规则"].waitForExistence(timeout: 8))

    say("slow")
    let stop = app.buttons["pulseStop"]
    XCTAssertTrue(stop.waitForExistence(timeout: 8))
    stop.tap()
    XCTAssertTrue(app.staticTexts["已停止。"].waitForExistence(timeout: 8))
    XCTAssertTrue(stop.waitForNonExistence(timeout: 5))
    capture(app, "pulse-stopped")

    // The list shows what a session reported after the last words.
    app.buttons["pulseBack"].tap()
    XCTAssertTrue(app.staticTexts["补上接口测试：新增 12 个测试，全部通过。"].waitForExistence(timeout: 10) || row.label.contains("补上接口测试：新增 12 个测试"), row.label)
    capture(app, "pulse-row-report")
  }

  func testVoice() throws {
    let clip = ProcessInfo.processInfo.environment["PULSE_LAB_EXPECTED"] ?? ""
    guard clip.hasSuffix("speech.m4a") else { throw XCTSkip("Run PULSE_ONLY_TEST=testVoice bash Mobile/pulse.sh verify") }
    let app = try launch(voice: clip)
    let position = app.staticTexts["position"]
    XCTAssertTrue(position.wait(for: \.label, toEqual: "1 / 3", timeout: 40))
    let reply = try onScreen(app, "reply")
    func dictate(until done: String) throws {
      try onScreen(app, "dictate").tap()
      XCTAssertTrue(element(app, "voiceLine").waitForExistence(timeout: 5))
      capture(app, done + "-recording")
      // Typing goes on while recording. The words join what is there by then.
      Thread.sleep(forTimeInterval: 1)
      app.buttons["停止录音"].firstMatch.tap()
      XCTAssertTrue(element(app, "voiceLine").waitForNonExistence(timeout: 30))
      Thread.sleep(forTimeInterval: 1)
      capture(app, done)
    }
    try dictate(until: "voice-empty-field")
    let first = try XCTUnwrap(reply.value as? String)
    XCTAssertTrue(first.contains("Codex") && first.contains("改动"), first)
    reply.tap()
    reply.typeText(" EDITED")
    try dictate(until: "voice-after-edit")
    let second = try XCTUnwrap(reply.value as? String)
    // The tap decides where the typed word goes. The new words come after everything.
    XCTAssertTrue(second.contains("EDITED") && second.hasSuffix(first), "What was typed is gone: \(second)")
    XCTAssertEqual(second.count, first.count * 2 + " EDITED".count, second)
    // The words go to whoever was chosen when the recording started, also when that changes before it ends.
    try address(app, "问 Pulse（不发给会话）")
    try onScreen(app, "dictate").tap()
    Thread.sleep(forTimeInterval: 1)
    try address(app, "回复 Claude")
    app.buttons["停止录音"].firstMatch.tap()
    XCTAssertTrue(element(app, "voiceLine").waitForNonExistence(timeout: 30))
    XCTAssertEqual(try onScreen(app, "reply").value as? String, second, "Words for Pulse ended up in the reply")
    try address(app, "问 Pulse（不发给会话）")
    XCTAssertEqual(try onScreen(app, "reply").value as? String, first)
    capture(app, "voice-for-pulse")
    try address(app, "回复 Claude")
    XCTAssertEqual(position.label, "1 / 3", "Speaking must not answer")
    XCTAssertFalse(app.staticTexts["sentStatus"].exists)
    XCTAssertTrue(try onScreen(app, "sendReply").isEnabled)
  }

  /// The Mac side is desktop.py, which refuses the recording. Apple Speech reads the same file, or says why not.
  /// It keeps the next recording forever, and everything else must go on meanwhile.
  func testVoiceWithoutMac() throws {
    let clip = ProcessInfo.processInfo.environment["PULSE_LAB_EXPECTED"] ?? ""
    guard clip.hasSuffix("refused.m4a") else { throw XCTSkip("Run PULSE_ONLY_TEST=testVoiceWithoutMac bash Mobile/pulse.sh verify") }
    let app = try launch(voice: clip)
    XCTAssertTrue(app.staticTexts["position"].waitForExistence(timeout: 40))
    let reply = try onScreen(app, "reply")
    reply.tap()
    reply.typeText("KEEP ")
    try onScreen(app, "dictate").tap()
    Thread.sleep(forTimeInterval: 1)
    app.buttons["停止录音"].firstMatch.tap()
    let permission = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
    if permission.waitForExistence(timeout: 10) { permission.buttons.element(boundBy: 1).tap() }
    let told = NSPredicate(format: "label CONTAINS %@", "测试拒绝")
    XCTAssertTrue(app.staticTexts.matching(told).firstMatch.waitForExistence(timeout: 50))
    capture(app, "voice-without-mac")
    print("TOLD", app.staticTexts.matching(told).firstMatch.label, "FIELD", reply.value ?? "")
    XCTAssertTrue((reply.value as? String)?.hasPrefix("KEEP") == true)

    let position = app.staticTexts["position"], writing = app.staticTexts["正在转写…"]
    let before = try XCTUnwrap(reply.value as? String)
    try onScreen(app, "dictate").tap()
    Thread.sleep(forTimeInterval: 1)
    app.buttons["停止录音"].firstMatch.tap()
    XCTAssertTrue(writing.waitForExistence(timeout: 3))
    XCTAssertTrue(position.wait(for: \.label, toEqual: "1 / 2", timeout: 10), "The recording holds up the refresh")
    XCTAssertTrue(writing.exists)
    capture(app, "refreshed-while-writing")
    // The tabs are hidden while typing.
    app.staticTexts["两种做法都可以。"].firstMatch.tap()
    app.buttons["设备"].tap()
    app.buttons["reconnect"].tap()
    let asked = Date.now
    XCTAssertTrue(app.buttons["reconnect"].wait(for: \.isEnabled, toEqual: true, timeout: 12), "The recording holds up the reconnection")
    XCTAssertTrue(app.staticTexts["在线"].waitForExistence(timeout: 10))
    print("RECONNECTED", Date.now.timeIntervalSince(asked))
    capture(app, "reconnected-while-writing")
    // Apple Speech takes over at once, and its words follow the ones already there.
    app.buttons["决策"].tap()
    let after = try onScreen(app, "reply")
    let grown = expectation(for: NSPredicate { field, _ in
      ((field as? XCUIElement)?.value as? String).map { $0.hasPrefix(before) && $0.count > before.count } == true
    }, evaluatedWith: after)
    wait(for: [grown], timeout: 15)
    print("AFTER", Date.now.timeIntervalSince(asked), after.value ?? "")
    capture(app, "written-after-reconnecting")
  }

  /// The phone starts while the network swallows its first connection, which Tailscale never gives up on.
  /// The Mac side is desktop.py.
  func testReconnect() throws {
    let gate = ProcessInfo.processInfo.environment["PULSE_LAB_EXPECTED"] ?? ""
    guard gate.hasPrefix("http://127.0.0.1:") else {
      throw XCTSkip("Run PULSE_ONLY_TEST=testReconnect bash Mobile/pulse.sh verify")
    }
    func turn(_ state: String) throws {
      let done = expectation(description: state)
      URLSession.shared.dataTask(with: try XCTUnwrap(URL(string: "\(gate)/\(state)"))) { _, _, error in
        XCTAssertNil(error)
        done.fulfill()
      }.resume()
      wait(for: [done], timeout: 5)
    }
    func stick() throws -> XCUIApplication {
      try turn("shut")
      let app = try launch()
      XCTAssertTrue(app.buttons["reconnect"].waitForExistence(timeout: 20))
      XCTAssertTrue(app.staticTexts["正在连接"].exists)
      try turn("open")
      return app
    }
    var app = try launch()
    waitForMac(app, 35)
    app.terminate()

    app = try stick()
    capture(app, "stuck")
    XCTAssertFalse(app.buttons["new"].wait(for: \.isEnabled, toEqual: true, timeout: 5), "It recovered by itself")
    app.buttons["reconnect"].tap()
    waitForMac(app, 10)
    XCTAssertFalse(app.buttons["reconnect"].exists)
    capture(app, "reconnected")

    // The same button is always on the devices page, also while everything works.
    app.buttons["设备"].tap()
    XCTAssertTrue(app.staticTexts["在线"].waitForExistence(timeout: 8))
    capture(app, "devices")
    // With a working network this takes under a second, too short to see. Hold it open.
    try turn("shut")
    app.buttons["reconnect"].tap()
    XCTAssertTrue(app.staticTexts["在线"].waitForNonExistence(timeout: 12))
    capture(app, "devices-reconnecting")
    try turn("open")
    XCTAssertTrue(app.buttons["reconnect"].wait(for: \.isEnabled, toEqual: true, timeout: 10))
    app.buttons["reconnect"].tap()
    XCTAssertTrue(app.staticTexts["在线"].waitForExistence(timeout: 10))
    app.terminate()

    // Nobody touches it this time.
    app = try stick()
    waitForMac(app, 40)
    capture(app, "reconnected-by-itself")
  }

  func testBackgroundOption() throws {
    let marker = ProcessInfo.processInfo.environment["PULSE_LAB_EXPECTED"] ?? ""
    guard marker.hasPrefix("PULSE-"), !marker.contains("|") else {
      throw XCTSkip("Run PULSE_ONLY_TEST=testBackgroundOption bash Mobile/pulse.sh verify")
    }
    let app = try launch()
    start(app, agent: "Codex", prompt: "Remember \(marker). Reply only READY. No tools.")
    let option = app.buttons["回复原会话"]
    XCTAssertTrue(option.waitForExistence(timeout: 120))
    capture(app, "background-card")
    option.tap()
    app.buttons["confirmChoice"].tap()
    let answer = app.staticTexts[marker].firstMatch
    XCTAssertTrue(answer.wait(for: \.isHittable, toEqual: true, timeout: 120))
    XCTAssertFalse(option.exists)
    capture(app, "background-answer")
  }

  private func start(_ app: XCUIApplication, agent: String, prompt: String) {
    waitForMac(app, 45)
    app.buttons["new"].tap()
    let picker = app.segmentedControls["provider"]
    XCTAssertTrue(picker.waitForExistence(timeout: 8))
    picker.buttons[agent].tap()
    XCTAssertTrue(picker.buttons[agent].isSelected)
    let input = app.textViews["prompt"]
    input.tap()
    input.typeText(prompt)
    capture(app, agent + "-new")
    app.buttons["submit"].tap()
  }

  private func verifyConversation(_ agent: String) throws {
    let app = try launch()
    let number = Int.random(in: 10000...99999)
    let first = "PULSE-\(number+37)"
    let second = "PULSE-\(number+49)"
    start(
      app, agent: agent,
      prompt: "Reply only with PULSE- followed by the sum of \(number) and 37. No tools.")
    XCTAssertTrue(app.staticTexts[first].waitForExistence(timeout: 120))
    XCTAssertTrue(app.staticTexts[agent].firstMatch.isHittable)
    let reply = app.descendants(matching: .any).matching(identifier: "reply").firstMatch
    XCTAssertTrue(reply.wait(for: \.isHittable, toEqual: true, timeout: 15))
    capture(app, agent + "-first")
    reply.tap()
    reply.typeText(
      "Add 12 to your previous result. Reply only with PULSE- and the new number. No tools.")
    app.buttons["sendReply"].firstMatch.tap()
    XCTAssertTrue(app.staticTexts[second].waitForExistence(timeout: 120))
    XCTAssertTrue(reply.wait(for: \.isHittable, toEqual: true, timeout: 15))
    capture(app, agent + "-second")
    try verifyHistory(app, expected: [second, first], name: agent)
  }

  private func verifyHistory(_ app: XCUIApplication, expected: [String], name: String) throws {
    let answer = app.staticTexts[expected[0]].firstMatch
    XCTAssertTrue(answer.wait(for: \.isHittable, toEqual: true, timeout: 8))
    let menu = try XCTUnwrap(
      app.buttons.matching(identifier: "more").allElementsBoundByIndex.last {
        $0.frame.midY < answer.frame.minY && $0.isHittable
      })
    menu.tap()
    app.buttons["showHistory"].firstMatch.tap()
    XCTAssertTrue(app.navigationBars["会话记录"].waitForExistence(timeout: 10))
    // The presenting feed can remain in the accessibility tree behind the sheet.
    let history = app.staticTexts.matching(identifier: "historyBody")
    XCTAssertTrue(history.firstMatch.waitForExistence(timeout: 8))
    XCTAssertEqual(history.allElementsBoundByIndex.map(\.label), expected)
    capture(app, name + "-history")
  }

  /// Uses the signed-in account and the Mac app in daily use, so it runs only when asked for by name.
  /// PULSE_LAB_EXPECTED=account:<project label>
  func testRealAccount() throws {
    let request = ProcessInfo.processInfo.environment["PULSE_LAB_EXPECTED"] ?? ""
    guard request.hasPrefix("account:") else { throw XCTSkip("Needs a signed-in account") }
    let project = String(request.dropFirst("account:".count))
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchEnvironment["PULSE_LAB_URL"] = ""
    app.launch()
    waitForMac(app, 60)
    app.buttons["new"].tap()
    let picker = app.segmentedControls["provider"]
    XCTAssertTrue(picker.waitForExistence(timeout: 8))
    picker.buttons["Claude"].tap()
    app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "项目")).firstMatch.tap()
    let choice = app.buttons.matching(NSPredicate(format: "label == %@", project)).firstMatch
    XCTAssertTrue(choice.waitForExistence(timeout: 8))
    choice.tap()
    let input = app.textViews["prompt"]
    input.tap()
    input.typeText("Reply only with PULSE-B2. No tools.")
    app.buttons["submit"].tap()
    let first = app.staticTexts["PULSE-B2"].firstMatch
    XCTAssertTrue(first.wait(for: \.isHittable, toEqual: true, timeout: 120))
    // Other real conversations sit next to this one. Only use the field on the same visible page.
    let fields = app.descendants(matching: .any).matching(identifier: "reply")
    XCTAssertTrue(fields.firstMatch.waitForExistence(timeout: 15))
    let reply = try XCTUnwrap(
      fields.allElementsBoundByIndex.first {
        $0.isHittable && $0.frame.minY > first.frame.maxY
      })
    reply.tap()
    reply.typeText("Reply only with PULSE-A1. No tools.")
    let send = app.buttons.matching(identifier: "sendReply")
    XCTAssertEqual(send.count, 1)
    XCTAssertTrue(first.isHittable && send.firstMatch.isHittable, "Another conversation is on screen")
    send.firstMatch.tap()
    let second = app.staticTexts["PULSE-A1"].firstMatch
    XCTAssertTrue(second.wait(for: \.isHittable, toEqual: true, timeout: 120))
    try verifyHistory(app, expected: ["PULSE-A1", "PULSE-B2"], name: "account")
  }

  func testNativeClaude() throws { try verifyConversation("Claude") }
  func testNativeCodex() throws { try verifyConversation("Codex") }

  // This scenario only reads an independently created lab conversation. No send or stop controls.
  func testExternalReadback() throws {
    let values = ProcessInfo.processInfo.environment["PULSE_LAB_EXPECTED"] ?? ""
    let expected = values.split(separator: "|").map(String.init)
    guard expected.count >= 2 else {
      throw XCTSkip("Run Mobile/pulse.sh readback with test markers")
    }
    let app = try launch()
    waitForMac(app, 45)
    app.buttons["会话"].tap()
    let row = app.buttons.matching(identifier: "postRow").matching(NSPredicate(format: "label CONTAINS %@", expected[0])).firstMatch
    XCTAssertTrue(row.waitForExistence(timeout: 10))
    row.tap()
    let answer = app.staticTexts[expected[0]].firstMatch
    XCTAssertTrue(answer.wait(for: \.isHittable, toEqual: true, timeout: 10))
    capture(app, "external-feed")
    try verifyHistory(app, expected: expected, name: "external")
  }

  /// The Mac side is desktop.py, which keeps swapping which of two projects was used last.
  func testProjectStaysWhileWriting() throws {
    guard ProcessInfo.processInfo.environment["PULSE_LAB_EXPECTED"] == "projects" else {
      throw XCTSkip("Run PULSE_ONLY_TEST=testProjectStaysWhileWriting bash Mobile/pulse.sh verify")
    }
    let app = try launch()
    waitForMac(app, 45)
    app.buttons["new"].tap()
    let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "项目")).firstMatch
    XCTAssertTrue(row.waitForExistence(timeout: 8))
    let chosen = row.label.hasSuffix("alpha") ? "alpha" : "beta"
    XCTAssertTrue(row.label.hasSuffix(chosen))
    let other = chosen == "alpha" ? "beta" : "alpha"
    let input = app.textViews["prompt"]
    input.tap()
    // Long enough for the order to swap several times.
    let end = Date.now.addingTimeInterval(32)
    var written = ""
    while Date.now < end {
      input.typeText("word ")
      written += "word "
      XCTAssertTrue(row.label.hasSuffix(chosen), "The project changed while writing: \(row.label)")
      Thread.sleep(forTimeInterval: 1)
    }
    XCTAssertEqual(input.value as? String, written)
    capture(app, "projects-written")
    // The list itself must have moved, or the checks above prove nothing.
    let names = NSPredicate(format: "label IN %@", ["alpha", "beta"])
    var swapped = false
    for _ in 0..<12 where !swapped {
      row.tap()
      let options = app.buttons.matching(names)
      XCTAssertTrue(options.firstMatch.waitForExistence(timeout: 5))
      let listed = options.allElementsBoundByIndex.sorted { $0.frame.minY < $1.frame.minY }
      XCTAssertEqual(listed.count, 2)
      swapped = listed[0].label == other
      XCTAssertTrue(listed.contains { $0.label == chosen && $0.isSelected })
      if swapped { capture(app, "projects-swapped") }
      // Picking the current project again closes the menu without a change.
      listed.first { $0.label == chosen }?.tap()
      Thread.sleep(forTimeInterval: 2)
    }
    XCTAssertTrue(swapped, "The order never changed")
    XCTAssertTrue(row.label.hasSuffix(chosen))
    app.buttons["submit"].tap()
    XCTAssertTrue(app.staticTexts["RECEIVED-" + chosen].waitForExistence(timeout: 20))
    capture(app, "projects-received")
  }

  func testStopCodex() throws {
    let app = try launch()
    start(
      app, agent: "Codex",
      prompt: "Write a 1200-word essay on the history of printing. Do not use tools.")
    let active = app.staticTexts.matching(NSPredicate(format: "label IN %@", ["已送达", "正在处理"]))
      .firstMatch
    XCTAssertTrue(active.waitForExistence(timeout: 45))
    capture(app, "Codex-active")
    app.buttons["stopTurn"].firstMatch.tap()
    app.buttons["确认停止"].firstMatch.tap()
    XCTAssertTrue(app.staticTexts["已停止"].waitForExistence(timeout: 30))
    capture(app, "Codex-stopped")
  }
}
