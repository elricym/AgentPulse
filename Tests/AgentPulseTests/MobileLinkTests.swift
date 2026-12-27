import AppKit
import SwiftUI
import XCTest
@testable import AgentPulse

/// Runs the real process and pipe code against a small stand-in for the receiver.
@MainActor final class MobileLinkTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!
    private var suite = ""
    private var opened = [URL]()
    private var links = [MobileLink]()

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("mobile-link-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suite = "agentpulse.tests.mobile." + UUID().uuidString
        defaults = UserDefaults(suiteName: suite)
        opened = []
    }

    override func tearDown() async throws {
        links.forEach { $0.shutdown() }
        links = []
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    private static let functions = """
    login() { echo 'pulse-status {"State":"login","Login":"'$1'","Account":"","Tailnet":"","Error":"","Phones":[]}' >&2; }
    ready() { echo 'pulse-status {"State":"ready","Login":"","Account":"'$1'","Tailnet":"example.com","Error":"","Phones":['$2']}' >&2; }
    wait_for() { while [ ! -e "$PULSE_DIR/$1" ]; do sleep 0.02; done; }

    """

    private func makeLink(_ script: String) throws -> MobileLink {
        let file = directory.appendingPathComponent("receiver")
        try ("#!/bin/bash\nPULSE_DIR='\(directory.path)'\n" + Self.functions + script).write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        let link = MobileLink(defaults: defaults, environment: ["PULSE_RECEIVER": file.path, "PULSE_LAB_DIR": directory.path])
        link.openURL = { [weak self] in self?.opened.append($0) }
        link.retryDelay = .milliseconds(20)
        links.append(link)
        return link
    }

    private func signal(_ name: String) { FileManager.default.createFile(atPath: directory.appendingPathComponent(name).path, contents: nil) }

    private func wait(for what: String, file: StaticString = #filePath, line: UInt = #line, until ready: () -> Bool) async throws {
        for _ in 0..<300 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out: \(what)", file: file, line: line)
    }

    func testOneClickOpensTheBrowserOnceAndEndsConnected() async throws {
        let link = try makeLink("""
        login https://login.test/a
        wait_for renew; login https://login.test/b
        wait_for done; ready me@example.com
        wait_for phone; ready me@example.com '{"ID":"p","Active":true,"Seen":0}'
        wait_for gone; ready me@example.com '{"ID":"p","Active":false,"Seen":1700000000}'
        cat >/dev/null
        """)
        XCTAssertEqual(link.stage, .signedOut)
        link.signIn()
        try await wait(for: "browser") { link.stage == .browser(URL(string: "https://login.test/a")!) }
        XCTAssertEqual(opened.map(\.absoluteString), ["https://login.test/a"])
        signal("renew")
        try await wait(for: "renewed link") { link.stage == .browser(URL(string: "https://login.test/b")!) }
        XCTAssertEqual(opened.count, 1, "A renewed link must not open another tab")
        link.signIn()
        XCTAssertEqual(opened.last?.absoluteString, "https://login.test/b")
        signal("done")
        try await wait(for: "signed in") { link.stage == .waitingForPhone }
        XCTAssertEqual(link.account, "me@example.com")
        signal("phone")
        try await wait(for: "phone") { link.stage == .connected }
        signal("gone")
        try await wait(for: "phone away") { link.stage == .phoneAway(Date(timeIntervalSince1970: 1_700_000_000)) }
        link.pause()
        XCTAssertEqual(link.stage, .paused)
        XCTAssertEqual(try makeLink("exit 0").stage, .paused, "The account is remembered")
    }

    func testCancelStopsTheReceiverAndLaunchDoesNotOpenABrowser() async throws {
        let link = try makeLink("login https://login.test/a; cat >/dev/null")
        link.signIn()
        try await wait(for: "browser") { !opened.isEmpty }
        link.pause()
        XCTAssertEqual(link.stage, .signedOut)
        XCTAssertFalse(link.isRunning)

        defaults.set(true, forKey: "agentpulse.mobile.enabled")
        defaults.set("me@example.com", forKey: "agentpulse.mobile.account")
        opened = []
        let relaunched = try makeLink("login https://login.test/c; cat >/dev/null")
        relaunched.resumeIfEnabled()
        try await wait(for: "expired login") { relaunched.stage == .signedOut }
        XCTAssertTrue(opened.isEmpty)
        relaunched.signIn()
        XCTAssertEqual(opened.map(\.absoluteString), ["https://login.test/c"], "Uses the link the receiver already reported")
    }

    private static let signsOut = """
    if [ -e "$PULSE_DIR/out" ]; then login https://login.test/next; cat >/dev/null; exit; fi
    ready old@example.com
    while read -r line; do case "$line" in *logout*) touch "$PULSE_DIR/out"; exit 0;; esac; done
    """

    func testSwitchingAccountsGoesStraightToTheNextLogin() async throws {
        let link = try makeLink(Self.signsOut)
        link.resume()
        try await wait(for: "ready") { link.stage == .waitingForPhone }
        link.signOut(another: true)
        XCTAssertTrue(link.isSigningOut)
        try await wait(for: "next login") { link.stage == .browser(URL(string: "https://login.test/next")!) }
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(link.account, "")
        XCTAssertFalse(link.isSigningOut)
    }

    func testSigningOutWhilePausedReachesTailscale() async throws {
        defaults.set("old@example.com", forKey: "agentpulse.mobile.account")
        let link = try makeLink(Self.signsOut)
        XCTAssertEqual(link.stage, .paused)
        link.signOut(another: false)
        try await wait(for: "signed out") { link.stage == .signedOut && !link.isSigningOut }
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("out").path))
        XCTAssertFalse(defaults.bool(forKey: "agentpulse.mobile.enabled"))
        XCTAssertTrue(opened.isEmpty)
    }

    func testRepeatedCrashesEndWithTheReasonAndCanBeRetried() async throws {
        let link = try makeLink("echo x >> \"$PULSE_DIR/runs\"; echo 'pulse-status {\"State\":\"connecting\",\"Login\":\"\",\"Account\":\"\",\"Tailnet\":\"\",\"Error\":\"\",\"Phones\":[]}' >&2; echo 'disk is full' >&2; exit 1")
        link.resume()
        try await wait(for: "failure") { if case .failed = link.stage { return true } else { return false } }
        guard case .failed(let reason) = link.stage else { return }
        XCTAssertTrue(reason.contains("disk is full"), reason)
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("runs"), encoding: .utf8).count, 8)
    }

    func testRequestsAreAnsweredAlongsideProjectUpdates() async throws {
        let link = try makeLink("""
        ready me@example.com
        read -r first; echo "$first" > "$PULSE_DIR/projects"
        echo '{"Action":"feed","ID":"","Text":"","Option":"","Project":"","Nonce":""}'
        read -r answer; echo "$answer" > "$PULSE_DIR/answer"; touch "$PULSE_DIR/answered"
        cat >/dev/null
        """)
        link.respond = { _ in .init(Error: String(repeating: "长", count: 60_000)) }
        link.offer(["/work/b", "/work/a"])
        link.resume()
        try await wait(for: "answer") { FileManager.default.fileExists(atPath: directory.appendingPathComponent("answered").path) }
        let projects = try String(contentsOf: directory.appendingPathComponent("projects"), encoding: .utf8)
        XCTAssertTrue(projects.hasPrefix("pulse-command {"), projects)
        XCTAssertTrue(projects.contains(#"["/work/a","/work/b"]"#), projects)
        XCTAssertGreaterThan(try Data(contentsOf: directory.appendingPathComponent("answer")).count, 180_000)
        link.offer(["/work/a"])
        XCTAssertEqual(link.projects, ["/work/a", "/work/b"], "A running receiver never loses a project")
    }

    private func ask(_ action: String, _ id: String, as label: String? = nil) -> String {
        "echo '{\"Action\":\"\(action)\",\"ID\":\"\(id)\",\"Text\":\"\",\"Option\":\"\"" + (label.map { ",\"ReqID\":\"\($0)\"" } ?? "") + "}'\n"
    }
    private var answers: [[String: Any]] {
        let text = (try? String(contentsOf: directory.appendingPathComponent("answers"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }

    /// Holds chosen requests until the test lets them go.
    private final class Desk {
        var started = [String](), finished = [String](), held = Set<String>()
        func respond(_ request: MobileBridge.Request) async -> MobileBridge.Response {
            started.append(request.ID)
            while held.contains(request.ID) { try? await Task.sleep(for: .milliseconds(5)) }
            finished.append(request.ID)
            // Longer than the pipe buffer, so lines would mix if two were written at once.
            return .init(Error: String(repeating: "长", count: 30_000), Selected: request.ID)
        }
    }

    func testReadsRunTogetherWhileWritesKeepTheirOrder() async throws {
        let link = try makeLink("ready me@example.com\n" + ask("voice", "voice", as: "1") + ask("reply", "first", as: "2")
            + ask("option", "second", as: "3") + ask("feed", "feed", as: "4") + ask("stop", "third", as: "5") + "cat > \"$PULSE_DIR/answers\"")
        let desk = Desk()
        desk.held = ["voice", "first"]
        link.respond = desk.respond
        link.resume()
        try await wait(for: "refresh during a recording and a reply") { self.answers.count == 1 }
        XCTAssertEqual(answers.first?["ReqID"] as? String, "4")
        XCTAssertEqual(Set(desk.started), ["voice", "first", "feed"], "The next message waits for the one before it")
        desk.held.remove("first")
        try await wait(for: "messages during a recording") { self.answers.count == 4 }
        XCTAssertEqual(desk.finished, ["feed", "first", "second", "third"])
        desk.held = []
        try await wait(for: "recording") { self.answers.count == 5 }
        let pairs = Dictionary(uniqueKeysWithValues: answers.map { ($0["ReqID"] as? String ?? "", $0["Selected"] as? String ?? "") })
        XCTAssertEqual(pairs, ["1": "voice", "2": "first", "3": "second", "4": "feed", "5": "third"])
    }

    func testRequestsWithoutIDsAreAnsweredInOrder() async throws {
        let link = try makeLink("ready me@example.com\n" + ask("voice", "voice") + ask("feed", "feed") + "cat > \"$PULSE_DIR/answers\"")
        let desk = Desk()
        desk.held = ["voice"]
        link.respond = desk.respond
        link.resume()
        try await wait(for: "recording") { desk.started == ["voice"] }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(desk.started, ["voice"])
        desk.held = []
        try await wait(for: "answers") { self.answers.count == 2 }
        XCTAssertEqual(answers.map { $0["Selected"] as? String }, ["voice", "feed"])
        XCTAssertNil(answers[0]["ReqID"])
    }

    func testAMessageWaitingItsTurnIsDroppedWithItsReceiver() async throws {
        let link = try makeLink("ready me@example.com\n" + ask("reply", "first", as: "1") + ask("reply", "second", as: "2") + "cat >/dev/null")
        let desk = Desk()
        desk.held = ["first"]
        link.respond = desk.respond
        link.resume()
        try await wait(for: "first message") { desk.started == ["first"] }
        link.pause()
        desk.held = []
        try await wait(for: "end of the first message") { desk.finished == ["first"] }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(desk.started, ["first"])
    }

    func testARequestThatCannotBeReadEndsTheReceiver() async throws {
        let link = try makeLink("echo x >> \"$PULSE_DIR/runs\"; ready me@example.com; " + ask("voice", "voice", as: "1") + "echo nonsense; cat >/dev/null")
        let desk = Desk()
        desk.held = ["voice"]
        link.respond = desk.respond
        link.resume()
        // The link starts it again, although the recording is still being written down.
        try await wait(for: "restart") { ((try? String(contentsOf: self.directory.appendingPathComponent("runs"), encoding: .utf8)) ?? "").count >= 4 }
        desk.held = []
    }

    func testRoutesRequestsToTheirOwnProject() {
        let session = NativeSession(id: "claude-1", provider: "claude", cwd: "/work/b", title: "t", updatedAt: .distantPast)
        let outside = NativeSession(id: "claude-2", provider: "claude", cwd: "/work/c", title: "t", updatedAt: .distantPast)
        func root(_ action: String, _ id: String) -> String? {
            MobileBridge.root(for: .init(Action: action, ID: id, Text: "hi", Option: "codex"),
                              sessions: [session, outside], projects: ["/work/a", "/work/b"])
        }
        XCTAssertEqual(root("nativeNew", "/work/b"), "/work/b")
        XCTAssertNil(root("nativeNew", "/work/c"))
        XCTAssertEqual(root("reply", session.mobileID), "/work/b")
        XCTAssertNil(root("reply", outside.mobileID))
        XCTAssertNil(root("stop", "native:gone:0"))
    }

    func testProjectsAreOrderedByTheirLatestSession() {
        func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }
        let used = [("/work/a", at(1)), ("/work/b", at(5)), ("/work/a", at(9)), ("/work/private", at(20)), ("/work/c", at(5))]
        XCTAssertEqual(MobileBridge.recent(used, among: ["/work/a", "/work/b", "/work/c", "/work/unused"]), ["/work/a", "/work/b", "/work/c"])
    }

    func testTraceNeverContainsConversationText() {
        let secret = "我的私密回复"
        XCTAssertFalse(MobileBridge.fingerprint(secret).contains("私密"))
        XCTAssertEqual(MobileBridge.fingerprint(" \(secret)\n"), MobileBridge.fingerprint(secret))
        XCTAssertEqual(MobileBridge.stateName("切窗发送 · 已回复：\(secret)"), "切窗发送")
        XCTAssertEqual(MobileBridge.stateName("已回复：\(secret)"), "已回复")
        XCTAssertEqual(MobileBridge.reference("/Users/me/work/app"), "project:app")
        XCTAssertEqual(MobileBridge.reference("native:claude-11112222-3333:99"), "native:222-3333")
    }

    func testAnUnfinishedTurnSaysWhatItIsWaitingFor() {
        let now = Date()
        var session = NativeSession(id: "claude-1", provider: "claude", cwd: "/work", title: "t", updatedAt: now.addingTimeInterval(-600))
        session.state = NativeSession.working
        XCTAssertEqual(session.progress(live: .tool, now: now), "正在处理")
        XCTAssertEqual(session.progress(live: .waiting, now: now), "等你在 Mac 上确认")
        XCTAssertEqual(session.progress(live: nil, now: now), "上一轮未完成")
        session.updatedAt = now
        XCTAssertEqual(session.progress(live: nil, now: now), "正在处理", "A turn that just started may not be tracked yet")
        session.state = NativeSession.unsent
        XCTAssertEqual(session.progress(live: .tool, now: now), "未发送", "A failed send is never shown as work in progress")
    }

    func testPhoneSeesOutcomesInsteadOfMacMechanics() {
        XCTAssertEqual(MobileBridge.cardState("正在发送 · 已回复：你好"), "正在发送")
        XCTAssertEqual(MobileBridge.cardState("已发送 · 已回复：你好"), "已发送")
        XCTAssertEqual(MobileBridge.cardState("已回复：你好"), "已发送")
        XCTAssertEqual(MobileBridge.cardState("已送达原会话 · 继续"), "已发送")
        XCTAssertEqual(MobileBridge.cardState("T3 已排队 · 继续"), "已排队")
        XCTAssertEqual(MobileBridge.cardState("切窗发送 · 继续"), "已发送", "Cards saved by an earlier version")
        XCTAssertEqual(MobileBridge.cardState("已复制（请 ⌘V 发送）"), "未发送")
        XCTAssertEqual(MobileBridge.cardState("已复制并切回原窗口"), "未发送")
        XCTAssertEqual(MobileBridge.phoneState("已接受"), "正在发送")
        XCTAssertEqual(MobileBridge.phoneState("已完成"), "已回复")
        for status in [AgentStatus.thinking, .tool, .waiting, .done, .idle, .error] {
            XCTAssertNotEqual(MobileBridge.sessionState(status), status.rawValue)
        }
    }

    func testPrivateFoldersAreNotOffered() {
        for path in ["/Users/me/work/app", "/Users/me/.codex/worktrees/1/app", "/Users/me/work/app/.claude/worktrees/x"] {
            XCTAssertTrue(MobileLink.isShareable(path, home: "/Users/me"), path)
        }
        for path in ["/", "/Users", "/Users/me", "/Users/me/.ssh", "/Users/me/.agent-pulse/master-workspace", "/private/tmp/x", "/tmp", "relative"] {
            XCTAssertFalse(MobileLink.isShareable(path, home: "/Users/me"), path)
        }
    }

    /// Writes one image per state when PULSE_SNAPSHOTS names a folder.
    func testRenderEveryState() async throws {
        guard let output = ProcessInfo.processInfo.environment["PULSE_SNAPSHOTS"] else { throw XCTSkip("Set PULSE_SNAPSHOTS") }
        let account = "me@example.com", projects = ["/Users/me/work/agent-pulse", "/Users/me/work/api"]
        let act: (MobileLinkScreen.Action) -> Void = { _ in }
        func signedIn(_ stage: MobileLink.Stage, slow: Bool = false, out: Bool = false, notice: String? = nil) -> MobileLinkScreen {
            MobileLinkScreen(stage: stage, account: account, tailnet: "example.com", projects: projects, isSlow: slow, isSigningOut: out, notice: notice, act: act)
        }
        let screens: [(String, MobileLinkScreen)] = [
            ("1-signed-out", .init(stage: .signedOut, act: act)),
            ("2-opening", .init(stage: .openingBrowser, act: act)),
            ("3-browser", .init(stage: .browser(URL(string: "https://x.test")!), act: act)),
            ("4-approval", signedIn(.approval)), ("5-waiting", signedIn(.waitingForPhone)), ("6-connected", signedIn(.connected)),
            ("7-away", signedIn(.phoneAway(Date(timeIntervalSinceNow: -300)))), ("8-paused", signedIn(.paused)),
            ("9-slow", signedIn(.connecting, slow: true)), ("a-signing-out", signedIn(.connected, out: true)),
            ("b-failed", signedIn(.failed("连接组件意外退出：" + String(repeating: "permission denied while opening state ", count: 5)), notice: "没能退出账号，请检查网络后再试。")),
        ]
        for (name, screen) in screens {
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: MobileLinkWindow.size), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.titlebarAppearsTransparent = true
            window.appearance = NSAppearance(named: .darkAqua)
            window.backgroundColor = NSColor(white: 0.085, alpha: 1)
            let view = NSHostingView(rootView: screen.background(Color(white: 0.085)).environment(\.controlActiveState, .key))
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(250))
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: output).appendingPathComponent(name + ".png"))
            window.close()
        }
    }
}
