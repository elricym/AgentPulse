import AppKit
import SwiftUI

/// Closing the window leaves the connection as it is.
@MainActor final class MobileLinkWindow: NSObject, NSWindowDelegate {
    static let shared = MobileLinkWindow()
    static let size = NSSize(width: 420, height: 468)
    var link: MobileLink? {
        didSet { link?.onStage = { [weak self] in self?.stageChanged(to: $0) } }
    }
    private var window: NSWindow?
    private var wasInBrowser = false

    func show() {
        guard let link else { return }
        let window = window ?? makeWindow(link)
        window.title = T("连接手机", "Connect Phone")
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func stageChanged(to stage: MobileLink.Stage) {
        if case .browser = stage { wasInBrowser = true; return }
        defer { wasInBrowser = false }
        // Back from the browser: come into view with the result, but leave keyboard focus alone.
        if wasInBrowser, let window, window.isVisible, stage != .paused, stage != .signedOut { window.orderFrontRegardless() }
    }

    private func makeWindow(_ link: MobileLink) -> NSWindow {
        let window = KeyClosableWindow(contentRect: NSRect(origin: .zero, size: Self.size),
                                       styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = T("连接手机", "Connect Phone")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = NSColor(Nocturne.ground)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.delegate = self
        let hosting = NSHostingController(rootView: MobileLinkView(link: link))
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.setContentSize(Self.size)
        window.center()
        self.window = window
        return window
    }

    func windowWillClose(_ notification: Notification) { PointerCursorController.shared.reset() }
}

/// The app has no main menu while it runs as an accessory, so ⌘W is handled here.
private final class KeyClosableWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

private struct MobileLinkView: View {
    @ObservedObject var link: MobileLink

    var body: some View {
        MobileLinkScreen(stage: link.stage, account: link.account, tailnet: link.tailnet, projects: link.projects,
                         isSlow: link.isSlow, isSigningOut: link.isSigningOut, notice: link.notice) { action in
            switch action {
            case .signIn: link.signIn()
            case .cancel, .pause: link.pause()
            case .resume: link.resume()
            case .switchAccount: link.signOut(another: true)
            case .signOut: link.signOut(another: false)
            case .openAdmin:
                if let url = URL(string: "https://login.tailscale.com/admin/machines") { NSWorkspace.shared.open(url) }
            }
        }
    }
}

struct MobileLinkScreen: View {
    enum Action { case signIn, cancel, resume, pause, switchAccount, signOut, openAdmin }
    let stage: MobileLink.Stage
    var account = ""
    var tailnet = ""
    var projects = [String]()
    var isSlow = false
    var isSigningOut = false
    var notice: String?
    let act: (Action) -> Void
    @State private var showsProjects = false
    @State private var confirmsSignOut = false

    var body: some View {
        VStack(spacing: 0) {
            LinkDiagram(stage: isSigningOut ? .paused : stage)
                .padding(.top, Space.unit * 14)
                .padding(.bottom, Space.xxxl)
            VStack(spacing: Space.s) {
                Text(title).type(.title, .semibold).accessibilityIdentifier("mobile.title")
                Text(message)
                    .type(.small)
                    .foregroundStyle(Nocturne.secondary)
                    .lineSpacing(Space.xs)
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: Space.unit * 84)
            }
            .id(title)
            .transition(.opacity)
            controls.padding(.top, Space.xxl)
            if let notice {
                Text(notice).type(.label).foregroundStyle(Nocturne.caution).padding(.top, Space.m)
            }
            Spacer(minLength: 0)
            if !account.isEmpty { details }
            else {
                Text(T("Agent Pulse 会作为独立设备登录，不影响系统里的 Tailscale。", "Agent Pulse signs in as its own device. The Tailscale app on this Mac is not affected."))
                    .type(.caption).foregroundStyle(Nocturne.secondary).padding(.bottom, Space.xxl)
            }
        }
        .frame(width: MobileLinkWindow.size.width, height: MobileLinkWindow.size.height)
        .ignoresSafeArea()
        .animation(.easeOut(duration: 0.22), value: title)
        .confirmationDialog(T("退出 \(account)？", "Sign out of \(account)?"), isPresented: $confirmsSignOut) {
            Button(T("退出登录", "Sign out"), role: .destructive) { act(.signOut) }
            Button(T("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(T("手机将无法连接这台 Mac，直到你重新登录。", "Your phone cannot reach this Mac until you sign in again."))
        }
    }

    private var title: String {
        if isSigningOut { return T("正在退出账号", "Signing out") }
        switch stage {
        case .signedOut: return T("连接 iPhone", "Connect your iPhone")
        case .openingBrowser: return T("正在打开浏览器", "Opening the browser")
        case .browser: return T("在浏览器中登录", "Sign in in the browser")
        case .approval: return T("等待管理员批准", "Waiting for admin approval")
        case .connecting: return T("正在连接", "Connecting")
        case .waitingForPhone: return T("打开手机上的 Agent Pulse", "Open Agent Pulse on your phone")
        case .phoneAway: return T("手机当前不在线", "Your phone is offline")
        case .connected: return T("手机已连接", "Phone connected")
        case .paused: return T("连接已暂停", "Connection paused")
        case .failed: return T("连接没有成功", "Could not connect")
        }
    }

    private var message: String {
        if isSigningOut { return T("正在从 Tailscale 移除这台 Mac 的登录。", "Removing this Mac’s sign-in from Tailscale.") }
        if isSlow { return T("Tailscale 还没有响应，请检查网络。\n恢复后会自动继续。", "Tailscale has not responded. Check your network.\nThis continues on its own once it is back.") }
        switch stage {
        case .signedOut: return T("登录与手机相同的 Tailscale 账号，\n就能在手机上查看会话、处理待拍板。", "Sign in with the same Tailscale account as your phone\nto read sessions and answer questions there.")
        case .openingBrowser: return T("正在向 Tailscale 获取登录页面。", "Getting the sign-in page from Tailscale.")
        case .browser: return T("选择与手机相同的账号。登录完成后，这里会自动继续。", "Choose the same account as your phone. This continues once you have signed in.")
        case .approval: return T("你的 Tailscale 组织需要批准新设备。\n批准后，这里会自动继续。", "Your Tailscale organization has to approve new devices.\nThis continues once it is approved.")
        case .connecting: return T("正在通过 Tailscale 接入网络。", "Joining the network through Tailscale.")
        case .waitingForPhone: return T("手机登录下面这个账号后会自动连上。如果一直没有反应，请检查两边的账号和 tailnet 是否一致。", "Your phone connects once it signs in with the account below. If nothing happens, check that both use the same account and tailnet.")
        case .phoneAway(let seen):
            let hint = T("打开手机上的 Agent Pulse 就会自动连上。", "Open Agent Pulse on your phone to connect.")
            let locale = Locale(identifier: PulseLanguage.isEnglish ? "en" : "zh-Hans")
            return seen.map {
                let when = $0.formatted(.relative(presentation: .named).locale(locale))
                return T("上次连接：\(when)。", "Last connected \(when).") + "\n" + hint
            } ?? hint
        case .connected: return T("可以在手机上查看会话、处理待拍板和发送任务。", "You can read sessions, answer questions and send tasks from your phone.")
        case .paused: return T("手机暂时连不上这台 Mac。登录已保留，随时可以继续。", "Your phone cannot reach this Mac for now. You are still signed in and can resume any time.")
        case .failed(let reason): return reason
        }
    }

    @ViewBuilder private var controls: some View {
        HStack(spacing: Space.s) {
            if isSigningOut {
                ProgressView().controlSize(.small).frame(height: ControlSize.medium)
            } else {
                switch stage {
                case .signedOut: primary(T("登录 Tailscale", "Sign in to Tailscale"), .signIn)
                case .openingBrowser:
                    ProgressView().controlSize(.small)
                    PillButton(title: T("取消", "Cancel")) { act(.cancel) }
                case .browser:
                    PillButton(title: T("取消", "Cancel")) { act(.cancel) }
                    PillButton(title: T("重新打开浏览器", "Open the browser again")) { act(.signIn) }
                case .approval: primary(T("打开 Tailscale 管理页面", "Open Tailscale admin"), .openAdmin)
                case .connecting: ProgressView().controlSize(.small).frame(height: ControlSize.medium)
                case .paused: primary(T("继续连接", "Resume"), .resume)
                case .failed: primary(T("重试", "Try again"), .resume)
                case .waitingForPhone, .phoneAway, .connected: EmptyView()
                }
            }
        }
    }

    private func primary(_ title: String, _ action: Action) -> some View {
        PillButton(title: title, weight: .main, wide: true) { act(action) }
            .frame(width: Space.unit * 50)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("mobile.primary")
    }

    private var details: some View {
        VStack(spacing: 0) {
            Divider()
            row(T("账号", "Account")) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(account).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    if !tailnet.isEmpty, tailnet != account {
                        Text(tailnet).type(.caption).foregroundStyle(Nocturne.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: Space.s)
                Menu {
                    Button(T("换一个账号…", "Use another account…")) { act(.switchAccount) }
                    Button(T("退出登录…", "Sign out…")) { confirmsSignOut = true }
                } label: {
                    HStack(spacing: Space.xs) {
                        Text(T("管理", "Manage"))
                        Image(systemName: "chevron.down").imageScale(.small)
                    }
                    .type(.label, .semibold).foregroundStyle(Nocturne.info).pill(.raised, inset: Space.m)
                }
                .menuStyle(.button).buttonStyle(Pressable()).menuIndicator(.hidden).fixedSize().disabled(isSigningOut)
            }
            Divider().padding(.leading, Space.xxl)
            row(T("项目", "Projects")) {
                Text(projects.isEmpty ? T("暂无，Mac 上有新会话时会自动加入", "None yet. New sessions on this Mac are added automatically.") : T("\(projects.count) 个可在手机上使用", "\(projects.count) available on your phone")).lineLimit(1)
                Spacer(minLength: Space.s)
                if !projects.isEmpty {
                    PillButton(title: T("查看", "View"), tint: Nocturne.info) { showsProjects = true }
                        .popover(isPresented: $showsProjects, arrowEdge: .top) { projectList }
                }
            }
            if canPause {
                Divider().padding(.leading, Space.xxl)
                row(T("连接", "Connection")) {
                    Text(T("打开 Agent Pulse 时自动连接", "Connects when Agent Pulse opens")).lineLimit(1)
                    Spacer(minLength: Space.s)
                    PillButton(title: T("暂停", "Pause"), tint: Nocturne.info) { act(.pause) }
                }
            }
        }
        .type(.label)
        .padding(.bottom, Space.s)
    }

    private var canPause: Bool {
        switch stage {
        case .approval, .connecting, .waitingForPhone, .phoneAway, .connected: return !isSigningOut
        default: return false
        }
    }

    private func row<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 0) {
            Text(label).foregroundStyle(Nocturne.secondary).frame(width: Space.unit * 20, alignment: .leading)
            content()
        }
        .padding(.horizontal, Space.xxl)
        .frame(minHeight: ControlSize.touch)
    }

    private var projectList: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text(T("同一 Tailscale 账号的设备可以查看这些项目的会话，并在其中发起任务。", "Devices on the same Tailscale account can read these projects’ sessions and start tasks in them."))
                .type(.caption).foregroundStyle(Nocturne.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: Space.s) {
                    ForEach(projects, id: \.self) { path in
                        VStack(alignment: .leading, spacing: 0) {
                            Text((path as NSString).lastPathComponent).type(.label, .medium)
                            Text(((path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath)
                                .type(.caption).foregroundStyle(Nocturne.secondary).lineLimit(1).truncationMode(.head)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: Space.unit * 55)
        }.padding(Space.l).frame(width: Space.unit * 75)
    }
}

/// The Mac, the phone, and how far the line between them has come.
private struct LinkDiagram: View {
    let stage: MobileLink.Stage
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var macIsReady: Bool {
        switch stage {
        case .waitingForPhone, .phoneAway, .connected: return true
        default: return false
        }
    }
    private var isWaiting: Bool {
        switch stage {
        case .openingBrowser, .browser, .approval, .connecting, .waitingForPhone: return true
        default: return false
        }
    }

    var body: some View {
        HStack(spacing: Space.l) {
            Image(systemName: "laptopcomputer")
                .type(.display, .thin)
                .foregroundStyle(macIsReady ? Color.primary : Color.secondary)
            ZStack {
                TimelineView(.animation(minimumInterval: 1 / 30, paused: !isWaiting || reduceMotion)) { context in
                    let shift = isWaiting && !reduceMotion ? context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) * -10 : 0
                    Line().stroke(isWaiting ? Nocturne.secondary : Nocturne.lineStrong,
                                  style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [2, 8], dashPhase: shift))
                }
                .opacity(stage == .connected ? 0 : 1)
                Line().trim(from: 0, to: stage == .connected ? 1 : 0)
                    .stroke(Nocturne.settled, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .animation(reduceMotion ? nil : .timingCurve(0.16, 1, 0.3, 1, duration: 0.7), value: stage == .connected)
            }
            .frame(width: Space.unit * 26, height: ControlSize.dot)
            Image(systemName: "iphone")
                .type(.display, .thin)
                .foregroundStyle(stage == .connected ? Color.primary : Color.secondary)
        }
        .frame(height: Space.unit * 16)
        .accessibilityHidden(true)
    }

    private struct Line: Shape {
        func path(in rect: CGRect) -> Path {
            Path { $0.move(to: CGPoint(x: 0, y: rect.midY)); $0.addLine(to: CGPoint(x: rect.maxX, y: rect.midY)) }
        }
    }
}

extension MobileLink.Stage {
    var menuTitle: String {
        switch self {
        case .signedOut: return T("连接手机…", "Connect phone…")
        case .openingBrowser, .browser: return T("连接手机（等待登录）…", "Connect phone (waiting for sign-in)…")
        case .approval: return T("连接手机（等待批准）…", "Connect phone (waiting for approval)…")
        case .connecting: return T("手机：正在连接…", "Phone: connecting…")
        case .waitingForPhone, .phoneAway: return T("手机：不在线…", "Phone: offline…")
        case .connected: return T("手机：已连接…", "Phone: connected…")
        case .paused: return T("手机：已暂停…", "Phone: paused…")
        case .failed: return T("手机：连接失败…", "Phone: could not connect…")
        }
    }
    var badge: Color? {
        switch self {
        case .connected: return Nocturne.settled
        case .browser, .approval, .failed: return Nocturne.caution
        default: return nil
        }
    }
}

struct MobileLinkButton: View {
    @ObservedObject var link: MobileLink
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "iphone")
                .type(.caption, .semibold)
                .foregroundColor(Nocturne.secondary)
                .disc(.raised, size: ControlSize.medium)
                .overlay(alignment: .topTrailing) {
                    if let badge = link.stage.badge { Circle().fill(badge).frame(width: ControlSize.dot, height: ControlSize.dot) }
                }
        }
        .buttonStyle(Pressable())
        .help(link.stage.menuTitle)
        .accessibilityLabel(Text(link.stage.menuTitle))
        .accessibilityIdentifier("mobile.open")
    }
}
