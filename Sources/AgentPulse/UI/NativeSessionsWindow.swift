import AppKit
import SwiftUI

/// What the sessions window shows when it opens.
enum NativeSessionTarget: Equatable {
    case last, new, pulse
    case session(String)
}

/// The window owns the watch, not the running turn. Closing it keeps in-flight work and drafts.
@MainActor
final class NativeSessionsWindow: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = NativeSessionsWindow()
    var openVoiceSettings: (() -> Void)?
    /// The one row that is not a session of a CLI.
    static let pulse = "pulse"
    @Published private(set) var selection: String?
    private var window: NSWindow?
    private var refreshTask: Task<Void, Never>?

    func show(_ target: NativeSessionTarget = .last) {
        let window = window ?? makeWindow()
        window.title = T("Agent Pulse · 原生会话", "Agent Pulse · Sessions")
        switch target {
        case .last: select(selection)
        case .new: select(nil)
        case .pulse: select(Self.pulse)
        case .session(let id): select(id)
        }
        if refreshTask == nil {
            refreshTask = Task { [weak window] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    if window?.isVisible == true { NativeSessions.shared.refresh() }
                }
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        #if DEBUG
        NativeWindowCheck.startIfRequested(window)
        #endif
    }

    #if DEBUG
    func sampleView(selecting id: String?) -> AnyView {
        selection = id
        return AnyView(NativeSessionsView(navigation: self))
    }
    #endif

    func select(_ id: String?) {
        selection = id
        NativeSessions.shared.watch(id == Self.pulse ? nil : id)
    }

    private func makeWindow() -> NSWindow {
        let size = NSSize(width: 980, height: 670)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = T("Agent Pulse · 原生会话", "Agent Pulse · Sessions")
        window.identifier = .init("native.window")
        window.backgroundColor = NSColor(Nocturne.ground)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.delegate = self
        let hosting = NSHostingController(rootView: NativeSessionsView(navigation: self))
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.setContentSize(size)
        window.contentMinSize = NSSize(width: 760, height: 490)
        window.center()
        window.setFrameAutosaveName("AgentPulseNativeSessions")
        self.window = window
        return window
    }

    func chooseFolder(_ apply: @escaping (String) -> Void) {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = T("选择项目", "Choose project")
        panel.beginSheetModal(for: window) { result in
            if result == .OK, let url = panel.url { apply(url.path) }
        }
    }

    func windowWillClose(_ notification: Notification) {
        refreshTask?.cancel()
        refreshTask = nil
        NativeSessions.shared.watch(nil)
        VoiceInputController.shared.cancel(target: "native-\(selection ?? "new")")
        PointerCursorController.shared.reset()
    }
}

/// Keep the original text until a local send has a terminal outcome. Any edit after
/// sending (including deliberately clearing a draft) supersedes that recovery copy.
struct NativeReplyDrafts {
    private var values = [String: String]()
    private var pending = [String: String]()

    subscript(key: String) -> String {
        get { values[key] ?? "" }
        set {
            pending.removeValue(forKey: key)
            values[key] = newValue.isEmpty ? nil : newValue
        }
    }

    mutating func submitted(_ key: String, sessionID: String) {
        let text = values.removeValue(forKey: key)
        if key == sessionID { pending[sessionID] = text }
    }

    mutating func reconcile(_ sessions: [NativeSession]) {
        guard !pending.isEmpty else { return }
        for session in sessions where !session.busy {
            guard let text = pending.removeValue(forKey: session.id) else { continue }
            if session.error != nil && (session.state == NativeSession.unsent || session.state == "失败") {
                values[session.id] = text
            }
        }
    }
}

private struct NativeSessionsView: View {
    @ObservedObject var navigation: NativeSessionsWindow
    @ObservedObject private var store = NativeSessions.shared
    @State private var filter = ""
    @State private var provider = AgentKind.codex
    @State private var cwd = ""
    @State private var drafts = NativeReplyDrafts()
    @State private var failure: String?
    @FocusState private var editing: Bool

    private var current: NativeSession? { store.sessions.first { $0.id == navigation.selection } }

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: Space.unit * 63).background(Nocturne.card)
            Divider()
            VStack(spacing: 0) {
                if navigation.selection == NativeSessionsWindow.pulse, let engine = store.engine {
                    PulseConversation(engine: engine, chat: engine.chat, draft: Binding(get: { drafts["pulse"] }, set: { drafts["pulse"] = $0 }),
                                      onOpenSession: openSession, onVoiceSetup: { navigation.openVoiceSettings?() })
                } else if let session = current {
                    header(session)
                    Divider()
                    NativeTimeline(session: session).id(session.id)
                    composer(session)
                } else if navigation.selection != nil {
                    ContentUnavailableView(T("暂时找不到这条会话", "This session is not here"), systemImage: "bubble.left",
                                           description: Text(T("请刷新会话列表，或选择其他会话。", "Refresh the list or choose another session.")))
                } else {
                    newSession
                    composer(nil)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Nocturne.ground)
        .onReceive(store.$sessions) { drafts.reconcile($0) }
        .onChange(of: navigation.selection) { _, _ in failure = nil }
    }

    /// Sessions that cannot be continued here open in their own app.
    private func openSession(_ id: String) {
        if let session = store.sessions.first(where: { $0.hostID == id }) { navigation.select(session.id) }
        else if let live = store.store?.sessions.first(where: { $0.id == id }) { store.store?.focus(session: live) }
        else { store.store?.flash(T("找不到这条会话的窗口", "This session’s window was not found")) }
    }

    private var sidebar: some View {
        VStack(spacing: Space.m) {
            HStack {
                Text(T("会话", "Sessions")).type(.title, .semibold).fixedSize()
                Spacer()
                RoundButton(icon: "arrow.clockwise", label: T("刷新会话 (⌘R)", "Refresh sessions (⌘R)"), size: ControlSize.compact) { store.refresh() }
                    .accessibilityIdentifier("native.refresh").keyboardShortcut("r")
                PillButton(title: T("新会话", "New"), icon: "square.and.pencil") {
                    if let session = current, drafts["new"].isEmpty {
                        cwd = session.cwd
                        provider = AgentKind(rawValue: session.provider) ?? .codex
                    }
                    filter = ""
                    failure = nil
                    navigation.select(nil)
                    editing = true
                }
                .keyboardShortcut("n").fixedSize()
                .accessibilityIdentifier("native.new")
            }
            .padding(.top, Space.l)
            NativeSearchField(text: $filter)
            if let chat = store.engine?.chat, PulseRow.shows(for: filter) {
                PulseRow(chat: chat, selected: navigation.selection == NativeSessionsWindow.pulse) { navigation.select(NativeSessionsWindow.pulse) }
            }
            NativeSessionRows(filter: filter, selection: navigation.selection) { navigation.select($0) }
        }
        .padding(.horizontal, Space.m)
    }

    private var newSession: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            Spacer()
            Text(T("新建原生会话", "New session")).type(.display, .semibold)
            Text(T("选择本机项目和 Agent，发送第一条消息后创建会话。", "Choose a project on this Mac and an agent. The session starts with your first message."))
                .foregroundStyle(Nocturne.secondary)
            HStack(spacing: Space.m) {
                ForEach([AgentKind.codex, .claude]) { choice in
                    let selected = provider == choice
                    Button { provider = choice } label: {
                        HStack(spacing: Space.s) {
                            AgentIcon(choice.mark)
                            Text(choice.displayName).type(.body, .semibold)
                            Spacer()
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected ? choice.accentColor : Nocturne.faint)
                        }
                        .surface(selected ? .tinted(choice.accentColor) : .card, inset: Space.l)
                    }
                    .buttonStyle(Pressable(wide: true))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("native.provider.\(choice.rawValue)")
                }
            }
            VStack(alignment: .leading, spacing: Space.s) {
                Text(T("项目目录", "Project folder")).type(.small, .medium)
                HStack(spacing: Space.s) {
                    TextField(T("输入项目的绝对路径", "Absolute path of the project"), text: $cwd)
                        .textFieldStyle(.plain).type(.small, design: .monospaced)
                        .accessibilityIdentifier("native.cwd")
                    Button {
                        navigation.chooseFolder { cwd = $0; editing = true }
                    } label: {
                        Label(T("选择…", "Choose…"), systemImage: "folder").foregroundStyle(Nocturne.info)
                    }
                    .buttonStyle(Pressable()).accessibilityIdentifier("native.chooseFolder")
                }
                .surface(.field(focused: false))
            }
            Spacer()
        }
        .frame(maxWidth: Space.unit * 125).padding(.horizontal, Space.xxxl)
    }

    private func header(_ session: NativeSession) -> some View {
        HStack(spacing: Space.m) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(session.title).type(.body, .semibold).lineLimit(1).help(session.title)
                Label(session.cwd, systemImage: "folder").type(.label).foregroundStyle(Nocturne.secondary)
                    .lineLimit(1).truncationMode(.middle).help(session.cwd).textSelection(.enabled)
            }
            Spacer(minLength: Space.xs)
            if let id = session.nativeID {
                NativeCopyButton(text: id, label: T("复制会话 ID", "Copy session ID"), caption: String(id.prefix(8)))
                    .accessibilityIdentifier("native.copyID")
            }
            ActivityPill(label: StateName.shown(store.progress(session)), color: session.error != nil ? Nocturne.claude : session.busy ? Nocturne.info : Nocturne.secondary,
                         highlighted: session.busy)
                .accessibilityElement(children: .combine).accessibilityIdentifier("native.state")
        }
        .padding(.horizontal, Space.xl).padding(.vertical, Space.m)
    }

    private func waitingHint(_ state: String) -> String? {
        switch state {
        case NativeSession.working: return T("正在原窗口处理，完成后可以在这里继续。", "Working in its own window. You can continue here when it is done.")
        case NativeSession.needsMac: return T("正在等你确认，请到原窗口处理。", "Waiting for your approval in its own window.")
        case NativeSession.unfinished: return T("上一轮没有完成，请到原窗口查看。", "The last turn did not finish. Check its own window.")
        case "结果未知": return T("未确认上一轮的结果，请先查看原窗口。", "The last turn’s result is not confirmed. Check its own window first.")
        default: return nil
        }
    }

    private func composer(_ session: NativeSession?) -> some View {
        let kind = session.flatMap { AgentKind(rawValue: $0.provider) } ?? provider
        let key = session?.id ?? "new"
        let text = Binding(get: { drafts[key] }, set: { drafts[key] = $0 })
        let directory = session?.cwd ?? (cwd as NSString).expandingTildeInPath
        let joins = session?.openTurn != nil
        let ready = (session.map { $0.canReply || joins } ?? !directory.isEmpty) && !text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let stop = session.flatMap { session in
            session.busy ? MessageComposerStop(title: session.daemon == nil ? T("停止", "Stop") : T("停止等待", "Stop waiting"),
                                               enabled: session.state != "正在停止") { store.stop(session.id) } : nil
        }
        return MessageComposer(id: key, text: text, placeholder: session == nil ? T("输入第一条消息…", "Write the first message…") : T("继续这条会话…", "Continue this session…"),
                               ready: ready, editing: $editing, stop: stop, send: {
            do {
                let id = try store.send(provider: kind.rawValue, cwd: directory, sessionID: session?.id, prompt: text.wrappedValue)
                drafts.submitted(key, sessionID: id)
                failure = nil
                navigation.select(id)
            } catch { failure = error.localizedDescription }
        }, onVoiceSetup: { navigation.openVoiceSettings?() }) {
            if let problem = failure ?? session?.error {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .type(.small).foregroundStyle(Nocturne.caution).textSelection(.enabled)
                    .lineLimit(3).help(problem).accessibilityIdentifier("native.error")
            }
            if let session, !session.busy && !session.canReply && session.error == nil {
                if joins {
                    Text(T("正在处理。现在发送的消息会加入当前这一轮。", "Working. A message sent now joins this turn."))
                        .type(.small).foregroundStyle(Nocturne.secondary).accessibilityIdentifier("native.joins")
                } else if let hint = waitingHint(store.progress(session)) {
                    Text(hint)
                        .type(.small).foregroundStyle(Nocturne.caution)
                }
            }
        } info: {
            AgentTagBadge(agent: kind)
            if let access = session?.inheritedAccess {
                Text(access).type(.label).foregroundStyle(Nocturne.caution).lineLimit(1)
                    .help(T("这条会话开在终端里。回复由原会话执行，权限和你在终端里输入时相同。", "This session is open in a terminal. It runs your reply itself, with the same permissions as typing there."))
                    .accessibilityIdentifier("native.access")
            } else {
                Text(kind == .codex ? T("只读沙箱", "Read-only sandbox") : T("工具已禁用", "Tools off")).type(.label).foregroundStyle(Nocturne.secondary)
            }
        }
    }
}

struct MessageComposerStop {
    let title: String
    var enabled = true
    let action: () -> Void
}

/// The field with the microphone and Send or Stop. Sessions and Pulse use the same one.
struct MessageComposer<Notes: View, Info: View>: View {
    let id: String
    @Binding var text: String
    let placeholder: String
    let ready: Bool
    let editing: FocusState<Bool>.Binding
    let stop: MessageComposerStop?
    let send: () -> Void
    let onVoiceSetup: () -> Void
    @ViewBuilder let notes: Notes
    @ViewBuilder let info: Info

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            notes
            ZStack(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder).foregroundStyle(Nocturne.secondary).padding(.leading, Space.xs).allowsHitTesting(false)
                }
                TextEditor(text: $text).scrollContentBackground(.hidden).focused(editing)
                    .accessibilityLabel(T("消息", "Message")).accessibilityIdentifier("native.prompt")
            }
            .type(.body).frame(height: Space.unit * 16)
            HStack(spacing: Space.s) {
                info
                Spacer()
                VoiceInputButton(target: "native-\(id)", text: $text, size: ControlSize.medium,
                                 onNeedsSetup: onVoiceSetup, onInserted: { editing.wrappedValue = true })
                if let stop {
                    Button(action: stop.action) {
                        Label(stop.title, systemImage: "stop.fill").type(.small, .semibold)
                            .foregroundStyle(Nocturne.alert).pill(.tinted(Nocturne.alert), height: ControlSize.medium, inset: Space.m)
                    }
                    .disabled(!stop.enabled)
                    .buttonStyle(Pressable()).accessibilityIdentifier("native.stop")
                } else {
                    Button(action: send) {
                        Label(T("发送", "Send"), systemImage: "arrow.up").type(.small, .semibold)
                            .foregroundStyle(ready ? Nocturne.onTint : Nocturne.faint)
                            .pill(ready ? .solid(Nocturne.info) : .raised, height: ControlSize.medium, inset: Space.m)
                    }
                    .disabled(!ready).keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(Pressable()).accessibilityIdentifier("native.send")
                    .help(T("发送消息 (⌘Return)", "Send message (⌘Return)"))
                }
            }
        }
        .surface(.field(focused: editing.wrappedValue), radius: Radius.xl)
        .padding(Space.xl).id(id)
    }
}

private struct NativeTimeline: View {
    let session: NativeSession

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Space.xxl) {
                ForEach(session.messages) { message in
                    let user = message.role == "user"
                    let agent = AgentKind(rawValue: session.provider) ?? .codex
                    MessageBlock(id: message.id, name: user ? T("你", "You") : agent.displayName, color: user ? Nocturne.info : agent.accentColor,
                                 text: message.text, date: message.date, user: user, growing: session.busy && message.id == session.messages.last?.id)
                }
                if session.busy {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(StateName.shown(session.state)).type(.small).foregroundStyle(Nocturne.secondary)
                    }
                } else if session.messages.isEmpty {
                    Text(T("暂无可显示的消息", "No messages to show")).foregroundStyle(Nocturne.secondary)
                }
            }
            .padding(Space.xl)
        }
        .defaultScrollAnchor(.bottom)
        .accessibilityIdentifier("native.history")
    }
}

/// One message in a conversation, with who said it and when.
struct MessageBlock: View {
    let id: String
    let name: String
    let color: Color
    let text: String
    let date: Date
    let user: Bool
    /// What the message refers to, on a line of its own.
    var about: String?
    /// Still being written, so it is not laid out as Markdown yet.
    var growing = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.s) {
                Text(name).fontWeight(.semibold).foregroundStyle(color)
                Text(date, format: .dateTime.month(.defaultDigits).day().hour().minute()).foregroundStyle(Nocturne.secondary)
                Spacer()
                NativeCopyButton(text: text, label: T("复制消息原文", "Copy message"))
            }
            .type(.label)
            if let about { Text(about).type(.label).foregroundStyle(Nocturne.secondary).lineLimit(1) }
            Group {
                if user || growing { Text(verbatim: text).type(.body).lineSpacing(Space.xs) }
                else { MarkdownMessageView(text: text, fontSize: TypeSize.body.rawValue, readingMode: true, expandsWidth: true) }
            }
            .textSelection(.enabled)
            .accessibilityIdentifier("native.message.\(id)")
        }
        .modifier(MessageGround(user: user))
    }
}

/// The user's own messages sit on a ground, the agent's run at full width.
private struct MessageGround: ViewModifier {
    let user: Bool
    func body(content: Content) -> some View {
        if user { content.surface(.tinted(Nocturne.info)) } else { content }
    }
}

private struct NativeCopyButton: View {
    let text: String
    let label: String
    var caption: String? = nil
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(text, forType: .string)
        } label: {
            HStack(spacing: Space.xs) {
                if let caption { Text(caption).type(.label, design: .monospaced) }
                Image(systemName: copied ? "checkmark" : "doc.on.doc").frame(width: ControlSize.small, height: ControlSize.small)
            }
        }
        .buttonStyle(HoverHighlightTextStyle())
        .accessibilityLabel(copied ? T("已复制", "Copied") : label)
        .help(caption == nil ? label : "\(label) · \(text)")
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}
