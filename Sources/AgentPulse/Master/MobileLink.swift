import AppKit
import Combine
import Foundation

/// The Mac's side of the iPhone connection: one receiver process and what it last reported.
/// The receiver signs in to Tailscale as its own device, apart from any system Tailscale client.
@MainActor final class MobileLink: ObservableObject {
    struct Phone: Decodable, Equatable {
        let ID: String
        var Active = false
        var Seen: Int64 = 0
    }
    /// One status line from the receiver. See Mobile/Network/daemon/status.go.
    struct Status: Decodable, Equatable {
        var State = "connecting"
        var Login = "", Account = "", Tailnet = "", Error = ""
        var Phones: [Phone] = []

        init(State: String = "connecting", Login: String = "", Account: String = "", Phones: [Phone] = []) {
            self.State = State
            self.Login = Login
            self.Account = Account
            self.Phones = Phones
        }
        init?(line: String) {
            let prefix = "pulse-status "
            guard line.hasPrefix(prefix),
                  let value = try? JSONDecoder().decode(Status.self, from: Data(line.dropFirst(prefix.count).utf8)) else { return nil }
            self = value
        }
    }
    enum Stage: Equatable {
        case signedOut
        case openingBrowser
        case browser(URL)
        case approval
        case connecting
        /// Signed in and listening. No phone has used this account's connection yet.
        case waitingForPhone
        case phoneAway(Date?)
        case connected
        case paused
        case failed(String)
    }

    @Published private(set) var stage = Stage.signedOut
    @Published private(set) var account = ""
    @Published private(set) var tailnet = ""
    @Published private(set) var projects = [String]()
    /// Set when Tailscale has not answered for a while, usually because the network is down.
    @Published private(set) var isSlow = false
    @Published private(set) var isSigningOut = false
    @Published var notice: String?

    var respond: ((MobileBridge.Request) async -> MobileBridge.Response)?
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    var onStage: ((Stage) -> Void)?

    private let defaults: UserDefaults
    private static let enabledKey = "agentpulse.mobile.enabled"
    private static let accountKey = "agentpulse.mobile.account"
    private let environment: [String: String]
    private var process: Process?
    private var input: FileHandle?
    private var latest: Status?
    /// The user clicked sign in and has not finished or cancelled.
    private var isSigningIn = false
    private var openedBrowser = false
    private var restartsForNewAccount = false
    private var sentLogout = false
    private var slowTimer: Task<Void, Never>?
    private var crashes = 0
    var retryDelay = Duration.seconds(2)

    init(defaults: UserDefaults = .standard, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.defaults = defaults
        self.environment = environment
        account = defaults.string(forKey: Self.accountKey) ?? ""
        if !account.isEmpty { stage = .paused }
    }

    var isSignedIn: Bool { !account.isEmpty }
    var isRunning: Bool { process != nil }

    // MARK: User actions

    /// Reconnects after launch when the user left the connection on. Never opens the browser.
    func resumeIfEnabled() {
        if environment["PULSE_RECEIVER"] != nil, environment["PULSE_PROJECT"] != nil { return start() }
        if defaults.bool(forKey: Self.enabledKey) { start() }
    }

    func signIn() {
        defaults.set(true, forKey: Self.enabledKey)
        notice = nil
        if case .browser(let url) = stage { return openURL(url) }
        isSigningIn = true
        openedBrowser = false
        guard let process else { return start() }
        setStage(.openingBrowser)
        // The receiver only reports changes, and it may already hold a login link.
        if let latest { apply(latest, from: process) }
    }

    func resume() {
        defaults.set(true, forKey: Self.enabledKey)
        notice = nil
        start()
    }

    /// Stops the receiver but keeps the Tailscale login for next time.
    func pause() {
        defaults.set(false, forKey: Self.enabledKey)
        shutdown()
    }

    /// Removes this Mac's login. With `another`, goes straight on to the next account.
    func signOut(another: Bool) {
        guard !isSigningOut else { return }
        notice = nil
        restartsForNewAccount = another
        isSigningOut = true
        sentLogout = false
        // Only a running receiver can tell Tailscale to forget this device. When paused, start it
        // and sign out once it has loaded the login.
        guard process != nil else { return start() }
        logOutWhenLoaded()
    }

    private func logOutWhenLoaded() {
        guard isSigningOut, !sentLogout, input != nil, latest?.Account.isEmpty == false else { return }
        sentLogout = true
        send(command: ["Name": "logout"])
    }

    func shutdown() {
        let old = process
        process = nil
        input = nil
        latest = nil
        if let old, old.isRunning { old.terminate() }
        isSigningIn = false
        isSigningOut = false
        restartsForNewAccount = false
        setStage(isSignedIn ? .paused : .signedOut)
    }

    /// Projects are only added while the receiver runs, so a phone never acts on a renamed entry.
    func offer(_ paths: [String]) {
        let next = Set(projects).union(paths).sorted()
        guard next != projects else { return }
        projects = next
        sendProjects()
    }

    // MARK: Receiver

    /// Each launch waits for the previous process, because two must never share one login directory.
    private var ending: Process?

    private func start() {
        guard process == nil else { return }
        guard let binary = receiverBinary() else {
            return setStage(.failed(T("这个版本缺少手机连接组件。安装 Go 后运行 make package 重新打包。", "This build has no phone connection. Install Go, then run make package again.")))
        }
        let process = Process(), input = Pipe(), output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: binary)
        var arguments = ["-desktop"]
        #if DEBUG
        if let directory = environment["PULSE_LAB_DIR"], let url = environment["PULSE_LAB_URL"] {
            arguments += ["-state", directory, "-test-control", url]
        }
        #endif
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        self.process = process
        latest = nil
        // A receiver that just quit must surface as an error here, not as a signal that ends the app.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        setStage(isSigningIn ? .openingBrowser : .connecting)
        let previous = ending
        ending = process
        Task { [weak self] in
            if let previous, previous.isRunning { await Task.detached { previous.waitUntilExit() }.value }
            guard let self, self.process === process else { return }
            do { try process.run() } catch {
                self.process = nil
                self.ending = nil
                return self.setStage(.failed(error.localizedDescription))
            }
            self.input = input.fileHandleForWriting
            self.sendProjects()
            self.readStatus(from: errors.fileHandleForReading, of: process)
            self.answerRequests(from: output.fileHandleForReading, of: process)
        }
    }

    /// Only touched by one pipe's handler, which never runs twice at once.
    private final class LineBuffer: @unchecked Sendable { var data = Data() }

    /// FileHandle.bytes shares one blocking reader across handles, so an idle request pipe would
    /// hold back every status update. Each pipe gets its own handler here.
    nonisolated private static func lines(from pipe: FileHandle) -> AsyncStream<String> {
        AsyncStream { continuation in
            let buffer = LineBuffer()
            pipe.readabilityHandler = { handle in
                let chunk = handle.availableData
                buffer.data.append(chunk)
                while let end = buffer.data.firstIndex(of: 10) {
                    continuation.yield(String(decoding: buffer.data[..<end], as: UTF8.self))
                    buffer.data = Data(buffer.data[(end + 1)...])
                }
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    if !buffer.data.isEmpty { continuation.yield(String(decoding: buffer.data, as: UTF8.self)) }
                    continuation.finish()
                }
            }
        }
    }

    private func readStatus(from pipe: FileHandle, of process: Process) {
        Task { [weak self] in
            let log = self?.openLog()
            var last = ""
            for await line in Self.lines(from: pipe) {
                if let status = Status(line: line) {
                    self?.apply(status, from: process)
                } else {
                    last = line
                    try? log?.write(contentsOf: Data((line + "\n").utf8))
                }
            }
            try? log?.close()
            await Task.detached { process.waitUntilExit() }.value
            self?.ended(process, reason: last)
        }
    }

    /// The receiver's name for a request. It pairs the answer with it, whatever order answers come in.
    private struct Label: Codable { var ReqID: String? }

    private struct Answer: Encodable {
        let label: Label
        let response: MobileBridge.Response
        func encode(to encoder: Encoder) throws {
            try response.encode(to: encoder)
            try label.encode(to: encoder)
        }
    }

    /// Refreshes and recordings change nothing, so each runs on its own. Everything else runs one at a time
    /// in the order it came, because a reply may type into the window in front.
    private func answerRequests(from pipe: FileHandle, of process: Process) {
        Task { [weak self] in
            var last: Task<Void, Never>?
            do {
                for await line in Self.lines(from: pipe) {
                    let data = Data(line.utf8)
                    let request = try JSONDecoder().decode(MobileBridge.Request.self, from: data)
                    let label = try JSONDecoder().decode(Label.self, from: data)
                    guard let self, self.process === process, self.respond != nil else { break }
                    // A receiver that names no request expects the answers in order.
                    if label.ReqID != nil, ["feed", "voice", "pulse"].contains(request.Action) {
                        Task { await self.answer(request, label, of: process) }
                    } else {
                        last = Task { [last] in
                            await last?.value
                            await self.answer(request, label, of: process)
                        }
                    }
                }
            } catch { NSLog("Mobile request failed: %@", error.localizedDescription) }
            // The receiver waits for an answer to every request and cannot outlive this loop.
            if process.isRunning { process.terminate() }
        }
    }

    /// The receiver may be gone by the time a request gets its turn, or its answer. Then neither counts.
    private func answer(_ request: MobileBridge.Request, _ label: Label, of process: Process) async {
        guard self.process === process, let respond else { return }
        let response = await respond(request)
        guard self.process === process else { return }
        do { write(try JSONEncoder().encode(Answer(label: label, response: response))) } catch {
            NSLog("Mobile request failed: %@", error.localizedDescription)
            if process.isRunning { process.terminate() }
        }
    }

    private let writer = DispatchQueue(label: "agentpulse.mobile.pipe")
    /// Answers can exceed the pipe buffer. One serial queue keeps lines whole and the main thread free.
    private func write(_ line: Data) {
        guard let input else { return }
        writer.async { try? input.write(contentsOf: line + Data([10])) }
    }

    private func send(command: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: command, options: .withoutEscapingSlashes) else { return }
        write(Data("pulse-command ".utf8) + data)
    }

    private func sendProjects() {
        guard !projects.isEmpty else { return }
        send(command: ["Name": "projects", "Projects": projects])
    }

    private func apply(_ status: Status, from source: Process) {
        guard process === source else { return }
        if status.State == "logoutFailed" {
            isSigningOut = false
            restartsForNewAccount = false
            notice = T("没能退出账号，请检查网络后再试。", "Could not sign out. Check your network and try again.")
            return
        }
        latest = status
        if status.State == "login" {
            crashes = 0
            // The receiver exits by itself once signed out, and this link ends with it.
            if isSigningOut, sentLogout { return }
            forgetAccount()
            if isSigningOut {
                guard restartsForNewAccount else { return pause() }
                isSigningOut = false
                restartsForNewAccount = false
                isSigningIn = true
                openedBrowser = false
            }
        } else if !status.Account.isEmpty {
            account = status.Account
            tailnet = status.Tailnet
            defaults.set(account, forKey: Self.accountKey)
            logOutWhenLoaded()
        }
        if status.State == "ready" {
            crashes = 0
            isSigningIn = false
        }
        let next = Self.stage(for: status, isSigningIn: isSigningIn)
        setStage(next)
        // Open once per click. A renewed link waits behind the button.
        if case .browser(let url) = next, !openedBrowser {
            openedBrowser = true
            openURL(url)
        }
    }

    /// A login link nobody asked for stays behind the sign in button.
    static func stage(for status: Status, isSigningIn: Bool) -> Stage {
        switch status.State {
        case "login":
            guard isSigningIn else { return .signedOut }
            guard let url = URL(string: status.Login), url.scheme == "https" else { return .openingBrowser }
            return .browser(url)
        case "approval": return .approval
        case "ready":
            if status.Phones.contains(where: \.Active) { return .connected }
            guard !status.Phones.isEmpty else { return .waitingForPhone }
            let seen = status.Phones.map(\.Seen).max() ?? 0
            return .phoneAway(seen > 0 ? Date(timeIntervalSince1970: Double(seen)) : nil)
        default: return .connecting
        }
    }

    private func ended(_ source: Process, reason: String) {
        if ending === source { ending = nil }
        guard process === source else { return }
        process = nil
        input = nil
        latest = nil
        if source.terminationReason == .exit, source.terminationStatus == 0 {
            // Signed out, here or from the Tailscale admin console.
            forgetAccount()
            let another = restartsForNewAccount, asked = isSigningOut
            isSigningOut = false
            restartsForNewAccount = false
            if another || isSigningIn { return signIn() }
            defaults.set(false, forKey: Self.enabledKey)
            if !asked { notice = T("这台 Mac 已在 Tailscale 中退出登录。", "This Mac was signed out in Tailscale.") }
            return setStage(.signedOut)
        }
        isSigningOut = false
        restartsForNewAccount = false
        crashes += 1
        if crashes <= 3 {
            setStage(.connecting)
            Task { [weak self] in
                try? await Task.sleep(for: self?.retryDelay ?? .zero)
                guard let self, self.process == nil, self.stage == .connecting else { return }
                self.start()
            }
        } else {
            setStage(.failed(T("连接组件意外退出", "The connection stopped unexpectedly") + (reason.isEmpty ? "。" : "：" + String(reason.prefix(240)))))
        }
    }

    private func forgetAccount() {
        account = ""
        tailnet = ""
        defaults.removeObject(forKey: Self.accountKey)
    }

    private func setStage(_ next: Stage) {
        guard next != stage else { return }
        stage = next
        slowTimer?.cancel()
        isSlow = false
        if next == .connecting || next == .openingBrowser {
            slowTimer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(12)) } catch { return }
                self?.isSlow = true
            }
        }
        onStage?(next)
    }

    private func receiverBinary() -> String? {
        let packaged = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("pulsed").path
        return [environment["PULSE_RECEIVER"], packaged].compactMap { $0 }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func openLog() -> FileHandle? {
        let files = FileManager.default
        let directory = environment["PULSE_LAB_DIR"].map { URL(fileURLWithPath: $0) }
            ?? files.homeDirectoryForCurrentUser.appendingPathComponent(".agent-pulse/mobile")
        let url = directory.appendingPathComponent("receiver.log")
        try? files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        files.createFile(atPath: url.path, contents: Data("--- start \(Date()) ---\n".utf8),
                         attributes: [.posixPermissions: 0o600])
        guard let handle = try? FileHandle(forWritingTo: url) else { return nil }
        _ = try? handle.seekToEnd()
        return handle
    }

    /// Folders where agents already work on this Mac. Home, temporary and tool-state folders stay private.
    nonisolated static func isShareable(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        guard path.hasPrefix("/"), path != "/", path != home, !home.hasPrefix(path + "/") else { return false }
        for root in ["/tmp", "/private/tmp", "/private/var", "/var"] where path == root || path.hasPrefix(root + "/") { return false }
        if path.hasPrefix(home + "/."), !path.contains("/worktrees/") { return false }
        return true
    }
}
