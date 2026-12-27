#if DEBUG
import AppKit
import SwiftUI

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// An opt-in test of the real window inside the isolated lab. All writes go through
/// controls in this window. No global keyboard/mouse automation or accessibility grant.
@MainActor
enum NativeWindowCheck {
    private static var started = false

    static func startIfRequested(_ window: NSWindow) {
        let env = ProcessInfo.processInfo.environment
        guard !started, let lab = env["PULSE_LAB_DIR"], let project = env["PULSE_PROJECT"],
              env["PULSE_NATIVE_WINDOW"] == "1", let scenario = env["PULSE_NATIVE_UI_TEST"],
              ["dry", "codex", "claude", "reopen-codex", "reopen-claude", "sync-codex", "sync-claude", "stop"].contains(scenario) else { return }
        started = true
        // SwiftUI creates its virtual accessibility nodes only after the host enters accessibility mode.
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(getpid()), "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        let check = WindowCheck(window: window, directory: URL(fileURLWithPath: lab), project: project, scenario: scenario)
        Task {
            do {
                try await check.run()
                check.finish("PASS")
            } catch {
                try? check.capture("failed")
                check.finish("FAIL \(error)\n\(check.diagnostic)")
            }
        }
    }
}

@MainActor
private struct WindowCheck {
    typealias Element = AnyObject
    let window: NSWindow
    let directory: URL
    let project: String
    let scenario: String

    private var elements: [Element] {
        var stack: [Element] = [window], output: [Element] = []
        if let content = window.contentView { stack.append(content) }
        var visited = Set<ObjectIdentifier>()
        while let element = stack.popLast(), output.count < 5000 {
            guard visited.insert(ObjectIdentifier(element)).inserted else { continue }
            output.append(element)
            stack.append(contentsOf: (element.accessibilityChildren?() ?? []).map { $0 as AnyObject })
        }
        return output
    }

    var diagnostic: String {
        elements.prefix(60).map { "\($0.accessibilityRole?()?.rawValue ?? "-") \($0.accessibilityIdentifier?() ?? "-") \(String(describing:$0.isAccessibilityEnabled?()))" }.joined(separator: "\n")
    }

    private func value(_ element: Element?) -> String? {
        let selector = NSSelectorFromString("accessibilityValue")
        guard let node = element as? NSObject, node.responds(to: selector) else { return nil }
        return node.perform(selector)?.takeUnretainedValue() as? String
    }

    private func control(_ name: String) -> Element? {
        elements.first { $0.accessibilityIdentifier?() == "native.\(name)" }
    }

    private func wait(_ reason: String, seconds: Int = 8, until ready: () -> Bool) async throws {
        for _ in 0..<(seconds * 5) {
            try await Task.sleep(for: .milliseconds(200))
            guard window.isVisible else { throw CheckFailure("Window closed") }
            if ready() { return }
        }
        throw CheckFailure(reason)
    }

    func press(_ name: String) async throws {
        try await wait("Not enabled: \(name)") { control(name)?.isAccessibilityEnabled?() == true }
        guard control(name)?.accessibilityPerformPress?() == true else { throw CheckFailure("Cannot press \(name)") }
    }

    func fill(_ name: String, _ text: String) async throws {
        try await wait("Missing \(name)") { control(name) != nil }
        guard let item = control(name) else { throw CheckFailure("Missing \(name)") }
        // AXValue can change only the field cell and leave its SwiftUI binding stale.
        let field = (item as? NSCell)?.controlView as? NSTextField
        let target = field ?? (item as? NSView)
        guard let target, target.window === window, window.makeFirstResponder(target),
              let editor = window.firstResponder as? NSTextView else { throw CheckFailure("Cannot focus \(name)") }
        editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await wait("Edit failed: \(name)", seconds: 2) { value(control(name)) == text }
    }

    func capture(_ stage: String) throws {
        guard let view = window.contentView,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw CheckFailure("Missing window content") }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let bytes = bitmap.representation(using: .png, properties: [:]) else { throw CheckFailure("No window image") }
        try bytes.write(to: directory.appendingPathComponent("\(scenario)-\(stage).png"))
    }

    func finish(_ message: String) {
        try? message.write(to: directory.appendingPathComponent("\(scenario).result"), atomically: true, encoding: .utf8)
    }

    func run() async throws {
        let provider = scenario.hasSuffix("claude") ? "claude" : "codex"
        let proof = directory.appendingPathComponent("\(provider).marker")
        try await wait("Window not ready") { control("new") != nil }
        if scenario.hasPrefix("reopen-") || scenario.hasPrefix("sync-") {
            let marker = try String(contentsOf: proof, encoding: .utf8)
            try await fill("search", marker)
            try await wait("No unique row after search") { sessionRows.count == 1 }
            guard let id = sessionRows.first?.accessibilityIdentifier?() else { throw CheckFailure("Missing row identifier") }
            try await press(String(id.dropFirst("native.".count)))
            try await waitForReply("\(marker)-OK")
            try capture("history")
            if scenario.hasPrefix("sync-") {
                let ready = directory.appendingPathComponent("\(scenario).ready")
                let external = directory.appendingPathComponent("\(scenario).external")
                try marker.write(to: ready, atomically: true, encoding: .utf8)
                try await wait("External turn did not finish", seconds: 120) { FileManager.default.fileExists(atPath: external.path) }
                let token = try String(contentsOf: external, encoding: .utf8)
                try await waitForReply("\(marker)-OUT")
                try capture("external")
                try await fill("prompt", "只回复刚才收到的第二个口令，末尾加上 -BACK。不要使用工具。")
                try await press("send")
                try await waitForReply("\(token)-BACK")
                try capture("returned")
            }
            return
        }
        let marker = "AP" + UUID().uuidString.prefix(8)
        try await press("new")
        try await press("provider.\(provider)")
        try await fill("cwd", project)
        let prompt = scenario == "stop" ? "不使用工具，逐行输出从 1 到 300 的整数。" : "请记住口令 \(marker)。不要使用工具，只回复 READY。"
        try await fill("prompt", prompt)
        try await wait("No enabled send button", seconds: 2) { control("send")?.isAccessibilityEnabled?() == true }
        try capture("draft")
        guard scenario != "dry" else { return }
        try await press("send")
        try await wait("No running state") { control("stop") != nil }
        try capture("running")
        if scenario == "stop" {
            try await wait("Agent did not start") { visibleText("已送达") || visibleText("执行中") }
            try await press("stop")
            try await wait("No confirmed stop", seconds: 15) { visibleText("已停止") && control("stop") == nil }
            try capture("stopped")
            return
        }
        try await waitForReply("READY")
        try capture("first")
        try await fill("prompt", "只输出上轮口令，末尾加上 -OK，禁止使用工具。")
        try await press("send")
        try await waitForReply("\(marker)-OK")
        try marker.write(to: proof, atomically: true, encoding: .utf8)
        try capture("second")
    }

    private var sessionRows: [Element] {
        elements.filter { $0.accessibilityIdentifier?()?.hasPrefix("native.session.") == true }
    }

    private func visibleText(_ text: String) -> Bool {
        elements.contains { value($0) == text || $0.accessibilityLabel?() == text }
    }

    private func waitForReply(_ answer: String) async throws {
        try await wait("Missing confirmed reply", seconds: 100) {
            visibleText(answer) && visibleText("已完成") && control("copyID") != nil && control("send") != nil && control("error") == nil
        }
    }
}
/// A synthetic pending card bound to a real, explicitly selected test thread. All events
/// enter through the production peek controls. No pasteboard content is read or written.
@MainActor
extension NativeWindowCheck {
    @MainActor private final class ActivationCount { var count = 0 }

    static func checkCard(store: StateStore, engine: WorkstreamEngine, directory: String) {
        Task { await runCard(store: store, engine: engine, directory: directory) }
    }

    private static func runCard(store: StateStore, engine: WorkstreamEngine, directory: String) async {
        let env = ProcessInfo.processInfo.environment
        guard let project = env["PULSE_PROJECT"],
              let provider = env["PULSE_TEST_PROVIDER"], ["codex", "claude", "t3"].contains(provider),
              let text = env["PULSE_TEST_TEXT"], !text.isEmpty else { return }
        let agent: AgentKind = provider == "claude" ? .claude : .codex
        let typed = env["PULSE_TEST_TYPED"] == "1"
        let rejection = env["PULSE_TEST_REJECT"] == "1"
        let host = provider == "t3" ? "T3 Code (Beta)" : agent.displayName
        let card: MasterDecisionCard
        if env["PULSE_TEST_STOP"] == "1" {
            let lab = URL(fileURLWithPath: directory)
            guard engine.listenForDeliveryCheck(at: lab.appendingPathComponent("master.sock").path) else { return }
            // Wait for the CLI to release the writer lock. Only exercise its independently reported thread.
            let marker = lab.appendingPathComponent("finished")
            for _ in 0..<1200 {
                if FileManager.default.fileExists(atPath: marker.path) { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let id = try? String(contentsOf: marker, encoding: .utf8), UUID(uuidString: id) != nil,
                  let found = engine.feedItems.first(where: {
                      $0.sessionID == "\(agent.rawValue)-\(id)" && $0.eventKind == "stop" &&
                      $0.state == .pending && $0.cwd.map(nativePath) == nativePath(project)
                  }) else { return }
            card = found
        } else {
            var target = env["PULSE_TEST_NATIVE_ID"]
            if let marker = env["PULSE_MOBILE_CARD"] {
                target = nil
                for _ in 0..<360 {
                    let rows = NativeSessions.shared.sessions.filter {
                        $0.provider == provider && $0.cwd == nativePath(project) && $0.canReply &&
                        $0.messages.first?.text.contains(marker) == true && $0.messages.last?.text == "READY"
                    }
                    if rows.count == 1 { target = rows[0].nativeID; break }
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
            guard let id = target, UUID(uuidString: id) != nil else { return }
            let stamp = Date()
            let option = MasterActionOption(id: "reply", label: "回复原会话", kind: .reply,
                                            replyText: typed ? "请只回复 BUTTON，禁止使用工具。" : text)
            card = MasterDecisionCard(id: UUID().uuidString, createdAt: stamp, updatedAt: stamp,
                sessionID: "\(agent.rawValue)-\(id)", agent: agent, projectName: host, eventKind: "stop",
                headline: "后台回复验证", state: .pending, options: [option], hostApp: host,
                cwd: project, sourceExcerpt: "验收用决策卡 · 仅回复本次测试线程")
            engine.prepareDeliveryCheck(card)
        }
        if env["PULSE_MOBILE_CARD"] != nil { return }
        guard let item = engine.attentionItems.first(where: { $0.cardID == card.id }) else { return }
        let presenter = IslandPresenter()
        let coordinator = IslandPeekCoordinator(presenter: presenter, store: store, engine: engine)
        coordinator.isIslandVisible = { false }
        let panel = NotchIslandPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 240),
                                     styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.backgroundColor = NSColor(white: 0.065, alpha: 1)
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentView = FirstMouseHostingView(rootView: PeekCardView(item: item, sessionName: host, others: 0,
            hasNotch: false, animated: false, onPeekAction: { coordinator.perform($0, on: $1) }, onVoiceSetup: {}).background(Color(white: 0.065)))
        panel.center()
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(getpid()), "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        let check = WindowCheck(window: panel, directory: URL(fileURLWithPath: directory), project: project, scenario: "card")
        let workspace = NSWorkspace.shared
        let front = workspace.frontmostApplication
        let clipboard = NSPasteboard.general.changeCount
        let changes = ActivationCount()
        let observer = workspace.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main) { _ in MainActor.assumeIsolated { changes.count += 1 } }
        panel.orderFrontRegardless()
        Task {
            defer { workspace.notificationCenter.removeObserver(observer); panel.orderOut(nil) }
            do {
                if typed {
                    panel.makeKey()
                    try await check.fill("card.input", text)
                }
                try await Task.sleep(for: .milliseconds(300))
                try check.capture("before")
                let replies = item.peekActionOptions.filter { $0.kind == .reply }
                let reply: MasterActionOption
                if let choice = env["PULSE_TEST_CHOICE"] {
                    guard replies.map(\.label) == ["A「星河」", "B「极光」"],
                          let selected = replies.first(where: { $0.label.hasPrefix(choice) }) else {
                        throw CheckFailure("Missing A/B buttons")
                    }
                    reply = selected
                } else {
                    guard let first = replies.first else { throw CheckFailure("Missing reply") }
                    reply = first
                }
                try await check.press(typed ? "card.send" : "card.\(reply.id)")
                panel.orderOut(nil)
                for _ in 0..<450 {
                    try await Task.sleep(for: .milliseconds(100))
                    if engine.feedItems.first(where: { $0.id == card.id })?.state == .resolved || engine.deliveryErrors[card.id] != nil { break }
                }
                try await Task.sleep(for: .milliseconds(500))
                let done = engine.feedItems.first { $0.id == card.id }
                let failure = engine.deliveryErrors[card.id]
                let proof = "front=\(front?.bundleIdentifier ?? "unknown") pid=\(front?.processIdentifier ?? -1)→\(workspace.frontmostApplication?.processIdentifier ?? -1) activations=\(changes.count) clipboard=\(clipboard)→\(NSPasteboard.general.changeCount) card=\(done?.state.rawValue ?? "missing") feedback=\(failure ?? done?.chosenOptionLabel ?? "unknown")"
                let ok = rejection ? done?.state == .pending && failure != nil : done?.state == .resolved && failure == nil
                let stable = front != nil && front?.processIdentifier == workspace.frontmostApplication?.processIdentifier && changes.count == 0 && NSPasteboard.general.changeCount == clipboard
                check.finish((ok && stable ? "PASS " : "FAIL ") + proof)
            } catch { check.finish("FAIL \(error)\n\(check.diagnostic)") }
        }
    }
}

/// Walks the decision queue with demo data in a window placed off screen, and saves what it looks like.
/// It never becomes key, so it cannot take keystrokes from whoever is using this Mac.
@MainActor
enum FocusCheck {
    static func start(store: StateStore, engine: WorkstreamEngine, directory: String) {
        Task {
            let presenter = IslandPresenter()
            presenter.showLiveActivity = false
            let desk = FocusDesk(engine: engine)
            presenter.metrics = NotchMetrics(drawsNotch: true, notchWidth: 186, notchHeight: 32)
            presenter.phase = .expanded
            let size = presenter.surfaceSize
            let panel = NotchIslandPanel(contentRect: NSRect(origin: CGPoint(x: -4000, y: -4000), size: size),
                                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.backgroundColor = NSColor(white: 0.12, alpha: 1)
            panel.appearance = NSAppearance(named: .darkAqua)
            panel.contentView = FirstMouseHostingView(rootView: NotchIslandView(
                presenter: presenter, store: store, engine: engine, desk: desk, onExpand: {}, onCollapse: {},
                onPeekAction: { _, _ in }, onOpenSettings: { _ in }, onOpenNativeSessions: { _ in }, onOpenMobileLink: {}, onQuit: {}))
            panel.setFrame(NSRect(origin: CGPoint(x: -4000, y: -4000), size: size), display: true)
            panel.orderFrontRegardless()
            let check = WindowCheck(window: panel, directory: URL(fileURLWithPath: directory), project: "", scenario: "focus")
            var step = "launch"
            @MainActor func shot(_ name: String) async throws {
                step = name
                try await Task.sleep(for: .milliseconds(500))
                try check.capture(name)
            }
            func expect(_ ok: Bool, _ reason: String) throws { if !ok { throw CheckFailure(reason) } }
            let clipboard = NSPasteboard.general.changeCount
            var activations: [String] = []
            let watcher = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { activations.append(step) }
            }
            defer { NotificationCenter.default.removeObserver(watcher) }
            let activeAtLaunch = NSApp.isActive
            do {
                presenter.peekItem = engine.attentionItems.first
                presenter.phase = .peek
                panel.setContentSize(presenter.surfaceSize)
                try await shot("0-peek")
                presenter.phase = .expanded
                panel.setContentSize(size)
                try await shot("1-decide")
                desk.reading = .payload
                try await shot("2-payload")
                desk.reading = .excerpt
                try await shot("3-excerpt")
                desk.reading = nil
                let first = desk.queue.current?.id
                desk.queue.drafts[first ?? ""] = "先别动"
                try expect(desk.perform(.snooze), "Snooze refused")
                try await shot("4-snoozed")
                try expect(desk.queue.current?.id != first && desk.queue.snoozed.first?.id == first, "Snooze did not move on")
                try expect(engine.feedItems.first { $0.id == first }?.state == .pending, "Snooze answered the session")
                try expect(desk.perform(.choose(0)), "Choice refused")
                try await shot("5-result")
                desk.queue.page = .record
                try await shot("6-record")
                desk.queue.show(first ?? "")
                try expect(desk.queue.drafts[first ?? ""] == "先别动", "Draft lost")
                desk.queue.drafts[first ?? ""] = nil
                desk.advancesAfterChoice = true
                _ = desk.perform(.choose(1))
                try await shot("7-advanced")
                let last = desk.queue.current?.id
                try expect(desk.perform(.ignore), "Leaving it alone refused")
                try expect(engine.feedItems.first { $0.id == last }?.state == .resolved, "Leaving it alone did not close it")
                desk.advancesAfterChoice = false
                try await shot("8-quiet")
                presenter.selectedTab = .inbox
                try await shot("9-inbox")
                NativeSessions.shared.showSample(.sample(now: Date()))
                presenter.selectedTab = .sessions
                try await shot("10-sessions")
                try expect(desk.queue.items.isEmpty, "Queue not empty")
                try expect(NSPasteboard.general.changeCount == clipboard, "Clipboard changed")
                try expect(!panel.isKeyWindow, "The panel became key")
                try expect(!NSApp.isActive && activations.isEmpty, "The app became active: launch=\(activeAtLaunch) during=\(activations)")
                check.finish("PASS")
            } catch { check.finish("FAIL \(error)") }
            NSApp.terminate(nil)
        }
    }
}
private extension [NativeSession] {
    static func sample(now: Date) -> [NativeSession] {
        [
            NativeSession(id: "a", provider: "codex", nativeID: "019f-sample", cwd: "/tmp/atlas-web", title: "拆分登录页的包体积", messages: [
                NativeMessage(id: "1", role: "user", text: "把登录页的首屏体积降到 200 KB 以下。", date: now.addingTimeInterval(-600)),
                NativeMessage(id: "2", role: "assistant", text: "已完成拆分。\n\n- 首屏 **184 KB**\n- 其余按需加载\n\n```swift\nlet size = 184\n```\n\n| 页面 | 体积 |\n| --- | --- |\n| 登录 | 184 KB |\n| 首页 | 212 KB |", date: now.addingTimeInterval(-60)),
            ], updatedAt: now, state: "已完成", canReply: true),
            NativeSession(id: "b", provider: "claude", nativeID: "c1a0-sample", cwd: "/tmp/billing", title: "检查退款流程的边界情况", updatedAt: now.addingTimeInterval(-3600), state: "正在处理", busy: true),
        ]
    }
}

private extension WorkstreamEngine {
    func showPulseSample(now: Date, entries: Int = .max) {
        let draft = MasterDecisionCard(id: "draft", createdAt: now, updatedAt: now, isPulseDraft: true, sessionID: "claude-billing", agent: .claude, projectName: "billing", eventKind: "stop",
            headline: T("把 Pulse 写的这条消息发给「检查退款流程的边界情况」？", "Send this message from Pulse to “检查退款流程的边界情况”?"), state: .pending,
            options: [MasterActionOption(id: "1", label: "直接回复原会话", kind: .reply, replyText: "部分退款也要走同一个幂等键，请补一个测试再提交。"), MasterActionOption(id: "2", label: "不发送", kind: .dismiss)])
        showSample(draft)
        showSample(MasterDecisionCard(id: "rule", createdAt: now, updatedAt: now, isPulseDraft: true, projectName: T("Pulse 的规则", "Pulse’s rules"), eventKind: "stop",
            headline: T("以后含有「跑测试」的回复，Pulse 可以不问你就发送？", "Let Pulse send replies containing “跑测试” without asking you?"),
            detail: T("会写进 policy.md：[ALLOW] 跑测试\n回复内容、按钮文字或项目路径里出现这段文字都算。", "Goes into policy.md: [ALLOW] 跑测试\nIt counts when the reply, the button or the project path contains this text."), state: .pending,
            options: [MasterActionOption(id: "1", label: T("写入规则", "Save the rule"), kind: .updatePolicy, policyDirective: "ALLOW", policyPattern: "跑测试"), MasterActionOption(id: "2", label: T("不写入", "Don’t save"), kind: .dismiss)]))
        func report(_ id: String, _ agent: AgentKind, _ project: String, _ title: String, _ text: String, _ verdict: SessionNews.Verdict?, _ seconds: Double, card: String? = nil, question: String? = nil) -> PulseMessage {
            PulseMessage(id: id, role: .session, text: text, createdAt: now.addingTimeInterval(-seconds),
                         news: SessionNews(session: "\(agent.rawValue)-\(id)", agent: agent, project: project, title: title, verdict: verdict, card: card, question: question))
        }
        showSample(MasterDecisionCard(id: "open", createdAt: now, updatedAt: now, sessionID: "codex-n5", agent: .codex, projectName: "atlas-web", eventKind: "stop",
            headline: "登录页首屏已降到 184 KB，现在合并吗？", state: .pending,
            options: [MasterActionOption(id: "1", label: "合并", kind: .reply, isRecommended: true, replyText: "合并", effect: "会合并到 main"), MasterActionOption(id: "2", label: "先跑一遍首页的测试", kind: .reply, replyText: "先跑一遍首页的测试")]))
        let sample = [
            report("n1", .claude, "docs", "整理发布说明", "发布说明已更新。", .nothing, 4000),
            report("n2", .codex, "search", "重建索引", "索引重建完成，耗时 4 分钟。", .nothing, 3600),
            report("n3", .claude, "billing", "检查退款流程的边界情况", "全额退款没有问题，部分退款会重复扣减。", .asked, 1800, card: "gone", question: "部分退款要不要走同一个幂等键？"),
            report("n4", .agy, "api", "清理旧接口", "删掉了 3 个没人调用的接口，测试通过。", .nothing, 1500),
            report("n5", .codex, "atlas-web", "拆分登录页的包体积", "首屏降到 184 KB。", .asked, 1000, card: "open", question: "登录页首屏已降到 184 KB，现在合并吗？"),
            report("n6", .claude, "docs", "整理发布说明", "补上了升级步骤。", nil, 950),
            PulseMessage(id: "1", role: .user, text: "现在有哪些事等我决定？", createdAt: now.addingTimeInterval(-900)),
            PulseMessage(id: "2", role: .master, text: "有 **2 件事**：\n\n- **billing**：部分退款要不要走同一个幂等键？\n- **atlas-web**：登录页首屏已降到 184 KB，等你确认合并。", createdAt: now.addingTimeInterval(-880)),
            PulseMessage(id: "3", role: .user, text: "合并会影响首页吗？", createdAt: now.addingTimeInterval(-400), about: "登录页拆包后现在合并吗？", problem: T("等了 3 分钟还没有回答。", "No answer after 3 minutes.")),
            PulseMessage(id: "3b", role: .user, text: "以后跑测试不用问我", createdAt: now.addingTimeInterval(-200), problem: T("Agent Pulse 退出了，没有得到回答。", "Agent Pulse quit before there was an answer."), drafts: ["rule"]),
            PulseMessage(id: "4", role: .user, text: "告诉 billing 走同一个幂等键，并补测试", createdAt: now.addingTimeInterval(-60)),
            PulseMessage(id: "5", role: .master, text: "消息写好了，你确认后再发给 billing。", createdAt: now.addingTimeInterval(-40), drafts: ["draft"]),
            PulseMessage(id: "6", role: .user, text: "atlas-web 的测试跑到哪了？", createdAt: now),
        ]
        chat.showSample(Array(sample.prefix(entries)), activity: entries < sample.count ? nil : T("正在看「拆分登录页的包体积」", "Reading “拆分登录页的包体积”"))
    }
}

/// Saves what the ordinary windows look like in light and dark. They stay off screen and never become key.
@MainActor
enum LookCheck {
    static func start(store: StateStore, engine: WorkstreamEngine, directory: String) {
        Task {
            let hooks = HookManager()
            hooks.refreshStatuses()
            let navigation = SettingsNavigation()
            let presenter = IslandPresenter()
            let now = Date()
            NativeSessions.shared.showSample(.sample(now: now))
            var pages: [(String, NSSize, () -> AnyView)] = SettingsSection.allCases.map { section in
                ("settings-\(section)", NSSize(width: 760, height: 900), {
                    navigation.section = section
                    return AnyView(SettingsView(navigation: navigation, presenter: presenter, store: store, engine: engine, hookManager: hooks))
                })
            }
            pages.append(("sessions", NSSize(width: 980, height: 670), { NativeSessionsWindow.shared.sampleView(selecting: "a") }))
            pages.append(("sessions-new", NSSize(width: 980, height: 670), { NativeSessionsWindow.shared.sampleView(selecting: nil) }))
            pages.append(("pulse-empty", NSSize(width: 980, height: 670), { engine.chat.showSample([]); return NativeSessionsWindow.shared.sampleView(selecting: "pulse") }))
            pages.append(("pulse-news", NSSize(width: 980, height: 900), { engine.showPulseSample(now: now, entries: 8); return NativeSessionsWindow.shared.sampleView(selecting: "pulse") }))
            pages.append(("pulse", NSSize(width: 980, height: 900), { engine.showPulseSample(now: now); return NativeSessionsWindow.shared.sampleView(selecting: "pulse") }))
            for (name, stage) in [("signin", MobileLink.Stage.signedOut), ("connected", .connected)] {
                pages.append(("phone-\(name)", MobileLinkWindow.size, {
                    AnyView(MobileLinkScreen(stage: stage, account: name == "signin" ? "" : "someone@example.com", projects: ["/tmp/atlas-web"], act: { _ in }))
                }))
            }
            pages.append(("conflict", NSSize(width: 480, height: 80), {
                AnyView(ConflictRow(workstream: Workstream(
                    id: "w", projectKey: "/tmp/atlas-web", projectName: "atlas-web", branch: "main", title: "", status: .active, summary: "",
                    conflictWarning: "Claude Code + Codex 正在同时修改 atlas-web (main)", sessionIDs: [], agents: [.claude, .codex],
                    createdAt: now, updatedAt: now), sessions: []).padding(Space.m))
            }))
            var report = "PASS"
            for (look, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                for (name, size, view) in pages {
                    let frame = NSRect(origin: CGPoint(x: -4000, y: -4000), size: size)
                    let window = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: appearance)
                    window.backgroundColor = NSColor(Nocturne.ground)
                    window.contentView = NSHostingView(rootView: view().frame(width: size.width, height: size.height).background(Nocturne.ground))
                    window.setFrame(frame, display: true)
                    window.orderFrontRegardless()
                    try? await Task.sleep(for: .milliseconds(500))
                    do { try WindowCheck(window: window, directory: URL(fileURLWithPath: directory), project: "", scenario: look).capture(name) }
                    catch { report = "FAIL \(look) \(name): \(error)" }
                    if window.isKeyWindow || NSApp.isActive { report = "FAIL \(look) \(name) took focus" }
                    window.orderOut(nil)
                }
            }
            try? report.write(to: URL(fileURLWithPath: directory).appendingPathComponent("look.result"), atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }
    }
}
#endif
