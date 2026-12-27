import SwiftUI

/// The Sessions page of the island: Pulse first, then the Codex and Claude sessions on this Mac. Each opens in the window.
struct SessionsTab: View {
    /// What the hooks report, by `NativeSession.hostID`. The catalog alone cannot tell which sessions run.
    let live: [String: AgentStatus]
    let open: (NativeSessionTarget) -> Void
    @State private var filter = ""

    var body: some View {
        VStack(spacing: Space.m) {
            HStack(spacing: Space.s) {
                NativeSearchField(text: $filter)
                PillButton(title: T("新会话", "New"), icon: "square.and.pencil") { open(.new) }
                    .fixedSize()
                    .accessibilityIdentifier("sessions.new")
            }
            if let chat = NativeSessions.shared.engine?.chat, PulseRow.shows(for: filter) {
                PulseRow(chat: chat, selected: false) { open(.pulse) }
            }
            NativeSessionRows(filter: filter, selection: nil, live: live) { open(.session($0)) }
        }
        .task {
            // Only while the page is on screen. Other clients may add or continue sessions meanwhile.
            while !Task.isCancelled {
                NativeSessions.shared.refresh()
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
    }
}

struct NativeSearchField: View {
    @Binding var text: String

    var body: some View {
        HStack(spacing: Space.xs) {
            Image(systemName: "magnifyingglass").foregroundStyle(Nocturne.secondary)
            TextField(T("搜索会话、项目或 ID", "Search sessions, projects or IDs"), text: $text)
                .textFieldStyle(.plain).accessibilityIdentifier("native.search")
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .accessibilityLabel(T("清空搜索", "Clear search")).buttonStyle(Pressable(wide: true))
            }
        }
        .surface(.field(focused: false), inset: Space.s)
    }
}

/// The same rows in the island and in the window's sidebar.
struct NativeSessionRows: View {
    @ObservedObject private var store = NativeSessions.shared
    let filter: String
    let selection: String?
    let live: [String: AgentStatus]
    let open: (String) -> Void

    init(filter: String, selection: String?, live: [String: AgentStatus] = [:], open: @escaping (String) -> Void) {
        self.filter = filter
        self.selection = selection
        self.live = live
        self.open = open
    }

    var body: some View {
        let sessions = store.sessions.matching(filter)
        if sessions.isEmpty {
            Text(store.sessions.isEmpty ? T("暂无本地会话", "No local sessions") : T("没有匹配的会话", "No matching sessions"))
                .foregroundStyle(Nocturne.secondary).padding(.top, Space.xl)
            Spacer()
        } else {
            ScrollView {
                LazyVStack(spacing: Space.xs) {
                    ForEach(sessions) { session in
                        NativeSessionRow(session: session, selected: session.id == selection, live: session.hostID.flatMap { live[$0] }) { open(session.id) }
                    }
                }
                .padding(.bottom, Space.m)
            }
        }
    }
}

extension [NativeSession] {
    func matching(_ filter: String) -> [NativeSession] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return self }
        return self.filter { session in
            [session.title, session.cwd, session.provider, session.nativeID ?? ""].contains {
                $0.localizedCaseInsensitiveContains(query)
            }
        }
    }
}

struct NativeSessionRow: View {
    let session: NativeSession
    let selected: Bool
    var live: AgentStatus? = nil
    let activate: () -> Void
    @State private var hovered = false

    private var running: Bool { session.busy || live?.isActive == true }
    private var stuck: Bool { !session.busy && (session.error != nil || live?.needsAttention == true) }
    private var state: String {
        if let live, live.isActive || live.needsAttention { return live.displayLabel }
        return StateName.shown(NativeSessions.shared.progress(session))
    }

    var body: some View {
        let agent = AgentKind(rawValue: session.provider) ?? .codex
        Button(action: activate) {
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack(spacing: Space.xs) {
                    AgentIcon(agent.mark, size: ControlSize.mark, speaks: true)
                    Text(URL(fileURLWithPath: session.cwd).lastPathComponent).lineLimit(1)
                    Spacer(minLength: 0)
                    if running || stuck {
                        PulseBeacon(color: stuck ? Nocturne.caution : Nocturne.info, isPulsing: !stuck, size: Space.xs)
                    }
                    Text(session.updatedAt, format: .dateTime.month(.defaultDigits).day().hour().minute())
                        .monospacedDigit().fixedSize()
                }
                .type(.label).foregroundStyle(Nocturne.secondary)
                Text(session.title).multilineTextAlignment(.leading).lineLimit(2)
                    .type(.small, selected ? .semibold : .regular)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .surface(selected ? .choice(on: true) : .quiet, hovered: hovered)
        }
        .buttonStyle(Pressable(wide: true))
        .onHover { hovered = $0 }
        .help("\(agent.displayName) · \(session.title)\n\(session.cwd)")
        .accessibilityLabel("\(agent.displayName) · \(session.title) · \(state)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("native.session.\(session.id)")
    }
}
