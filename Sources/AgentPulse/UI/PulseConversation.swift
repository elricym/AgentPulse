import SwiftUI

/// Pulse in the list of sessions. It is always first, whatever the order below it.
struct PulseRow: View {
    @ObservedObject var chat: PulseChat
    let selected: Bool
    let activate: () -> Void
    @State private var hovered = false

    var body: some View {
        let last = chat.last
        Button(action: activate) {
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack(spacing: Space.xs) {
                    PulseOrbView(mode: .idle, tone: .brand, size: ControlSize.mark, animated: false)
                    Text(verbatim: "Pulse").lineLimit(1)
                    Spacer(minLength: 0)
                    if chat.isReplying || last?.problem != nil {
                        PulseBeacon(color: chat.isReplying ? Nocturne.info : Nocturne.caution, isPulsing: chat.isReplying, size: Space.xs)
                    }
                    if let last {
                        Text(last.createdAt, format: .dateTime.month(.defaultDigits).day().hour().minute()).monospacedDigit().fixedSize()
                    }
                }
                .type(.label).foregroundStyle(Nocturne.secondary)
                Text(chat.activity ?? TrackedSession.line([last?.news?.title, last?.text].compactMap { $0 }.joined(separator: "："), limit: 120) ?? T("问问所有项目现在怎么样", "Ask how all your projects are doing"))
                    .multilineTextAlignment(.leading).lineLimit(2).type(.small, selected ? .semibold : .regular)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .surface(selected ? .choice(on: true) : .quiet, hovered: hovered)
        }
        .buttonStyle(Pressable(wide: true))
        .onHover { hovered = $0 }
        .help(T("和 Pulse 一直保留的对话", "Your lasting conversation with Pulse"))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("native.session.pulse")
    }

    /// Searching for a session hides it, unless the search is for Pulse.
    static func shows(for filter: String) -> Bool {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || "pulse".localizedCaseInsensitiveContains(query)
    }
}

/// The conversation itself. What Pulse wants to send to a session waits here for a click, like on its card.
struct PulseConversation: View {
    @ObservedObject var engine: WorkstreamEngine
    @ObservedObject var chat: PulseChat
    @Binding var draft: String
    let onOpenSession: (String) -> Void
    let onVoiceSetup: () -> Void
    @FocusState private var editing: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.m) {
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text(verbatim: "Pulse").type(.body, .semibold)
                    Text(T("所有会话的动态、你的决定和你们的对话，都在这一条里。", "What every session reports, what you decide and what you say, all in one place."))
                        .type(.label).foregroundStyle(Nocturne.secondary).lineLimit(1)
                }
                Spacer(minLength: Space.xs)
                ActivityPill(label: chat.isReplying ? T("正在回答", "Answering") : engine.brainBackend.shortLabel,
                             color: chat.isReplying ? Nocturne.info : Nocturne.secondary, highlighted: chat.isReplying)
            }
            .padding(.horizontal, Space.xl).padding(.vertical, Space.m)
            Divider()
            if chat.messages.isEmpty { suggestions } else { timeline }
            MessageComposer(id: "pulse", text: $draft, placeholder: T("问 Pulse，或让它转告某个会话…", "Ask Pulse, or have it pass something on…"),
                            ready: !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, editing: $editing,
                            stop: chat.isReplying ? .init(title: T("停止", "Stop"), action: engine.stopMasterReply) : nil,
                            send: { if engine.sendMasterMessage(draft) { draft = "" } }, onVoiceSetup: onVoiceSetup) {} info: {
                Text(T("发给会话前会先让你确认", "Asks you before sending to a session")).type(.label).foregroundStyle(Nocturne.secondary)
            }
        }
        .onAppear { editing = true }
    }

    private var suggestions: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Spacer()
            Text(T("问问 Pulse", "Ask Pulse")).type(.display, .semibold)
            ForEach([T("现在有哪些事等我决定？", "What is waiting for me?"), T("今天各个项目有什么进展？", "What happened in each project today?"),
                     T("哪些会话停下来还没做完？", "Which sessions stopped before they were done?")], id: \.self) { question in
                PillButton(title: question) { engine.sendMasterMessage(question) }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, Space.xxxl)
    }

    private var timeline: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Space.xxl) {
                ForEach(PulseChat.blocks(chat.messages)) { block in
                    switch block {
                    case .news(let group): PulseNews(engine: engine, group: group, open: onOpenSession)
                    case .message(let message): entry(message)
                    }
                }
                if chat.isReplying {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(chat.activity ?? T("正在想…", "Thinking…")).type(.small).foregroundStyle(Nocturne.secondary).lineLimit(1)
                    }
                }
            }
            .padding(Space.xl)
        }
        .defaultScrollAnchor(.bottom)
        .accessibilityIdentifier("pulse.history")
    }

    private func entry(_ message: PulseMessage) -> some View {
        VStack(alignment: .leading, spacing: Space.m) {
            MessageBlock(id: message.id, name: message.role == .user ? T("你", "You") : "Pulse", color: message.role == .user ? Nocturne.info : Nocturne.title,
                         text: message.text, date: message.createdAt, user: message.role == .user,
                         about: message.about.map { T("关于「\($0)」", "About “\($0)”") })
            if let problem = message.problem {
                HStack(spacing: Space.s) {
                    Label(problem, systemImage: "exclamationmark.triangle").type(.small).foregroundStyle(Nocturne.caution).textSelection(.enabled)
                    // Asking from a card starts on the card.
                    if message.about == nil {
                        PillButton(title: T("重试", "Try again")) { engine.retryMasterMessage(message) }.disabled(chat.isReplying)
                    }
                }
            }
            ForEach(engine.feedItems.filter { message.cards.contains($0.id) }) { PulseDraft(engine: engine, card: $0) }
        }
    }
}

/// What sessions reported between two messages. Open questions can be answered right here. The rest is one line each,
/// and only the newest are listed until the user asks for more.
private struct PulseNews: View {
    @ObservedObject var engine: WorkstreamEngine
    let group: [PulseMessage]
    let open: (String) -> Void
    @State private var all = false
    static let listed = 3

    var body: some View {
        let cards = Dictionary(engine.feedItems.map { ($0.id, $0) }) { $1 }
        let waiting = Set(group.filter { $0.news?.card.flatMap { cards[$0]?.state } == .pending }.map(\.id))
        let quiet = group.filter { !waiting.contains($0.id) }.map(\.id)
        let hidden = all || quiet.count <= Self.listed ? [] : Set(quiet.dropLast(Self.listed))
        VStack(alignment: .leading, spacing: Space.xs) {
            if !hidden.isEmpty {
                Button { all = true } label: {
                    Label(T("更早的 \(hidden.count) 条会话动态", "\(hidden.count) earlier reports"), systemImage: "chevron.down").type(.label)
                }
                .buttonStyle(HoverHighlightTextStyle()).accessibilityIdentifier("pulse.news.more")
            }
            ForEach(group.filter { !hidden.contains($0.id) }) { entry in
                if let news = entry.news {
                    if waiting.contains(entry.id), let card = news.card.flatMap({ cards[$0] }) {
                        PulseQuestion(engine: engine, news: news, card: card, date: entry.createdAt) { open(news.session) }.padding(.vertical, Space.xs)
                    } else {
                        PulseReport(news: news, text: entry.text, date: entry.createdAt, state: news.state(news.card.flatMap { cards[$0] })) { open(news.session) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

}

extension SessionNews {
    /// Where it stands now, in a few words. The card knows better than the report.
    @MainActor func state(_ card: MasterDecisionCard?) -> String {
        switch verdict {
        case nil: return T("Pulse 正在看", "Pulse is reading")
        case .nothing: return T("不用你处理", "Nothing for you")
        case .handled: return T("已自动处理", "Handled automatically")
        case .movedOn: return T("已继续", "Went on")
        case .asked:
            guard let card else { return T("问过你", "Asked you") }
            switch card.state {
            case .pending: return T("等你决定", "Waiting for you")
            case .expired: return StateName.shown("已过时")
            default: return StateName.shown(MobileBridge.cardState(card.chosenOptionLabel))
            }
        }
    }
}

private struct PulseReport: View {
    let news: SessionNews
    let text: String
    let date: Date
    let state: String
    let open: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack(spacing: Space.xs) {
                    AgentIcon(news.agent.mark, size: ControlSize.mark, speaks: true)
                    Text("\(news.project) · \(news.title)").type(.small, .medium).foregroundStyle(Nocturne.title).lineLimit(1)
                    Spacer(minLength: Space.s)
                    Text(state).foregroundStyle(news.failed ? Nocturne.alert : Nocturne.secondary).fixedSize()
                    Text(date, format: .dateTime.month(.defaultDigits).day().hour().minute()).monospacedDigit().foregroundStyle(Nocturne.faint).fixedSize()
                }
                .type(.label)
                // What was asked says more than how the session put it.
                Text(news.question ?? text).type(.small).foregroundStyle(Nocturne.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading).surface(.quiet, inset: Space.s, hovered: hovered)
        }
        .buttonStyle(Pressable(wide: true)).onHover { hovered = $0 }
        .help(T("打开这条会话", "Open this session"))
    }
}

/// An open question, with the same choices as in the Inbox. A click there and here does the same.
private struct PulseQuestion: View {
    @ObservedObject var engine: WorkstreamEngine
    let news: SessionNews
    let card: MasterDecisionCard
    let date: Date
    let open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.s) {
                AgentTagBadge(agent: news.agent, compact: true)
                Text("\(news.project) · \(news.title)").type(.label).foregroundStyle(Nocturne.secondary).lineLimit(1)
                Spacer(minLength: 0)
                Text(date, format: .dateTime.month(.defaultDigits).day().hour().minute()).type(.label).monospacedDigit().foregroundStyle(Nocturne.faint)
                RoundButton(icon: "arrow.up.right", label: T("打开这条会话", "Open this session"), size: ControlSize.compact, action: open)
                RoundButton(icon: "xmark", label: T("不处理：关闭这项，会话不会收到消息", "Leave it: close this. Nothing is sent."), size: ControlSize.compact) { engine.dismissCard(card.id) }
            }
            Text(card.headline).type(.body, .semibold).foregroundStyle(Nocturne.title).textSelection(.enabled)
            if let advice = card.advice, !advice.isEmpty { Text(advice).type(.small).foregroundStyle(Nocturne.secondary).textSelection(.enabled) }
            if let error = engine.deliveryErrors[card.id] { Text(error).type(.small).foregroundStyle(Nocturne.caution) }
            if engine.pendingDeliveries.contains(card.id) {
                Text(T("正在发送…", "Sending…")).type(.small).foregroundStyle(Nocturne.secondary)
            } else {
                VStack(spacing: Space.xs) {
                    ForEach(card.options.prefix(3)) { option in
                        Button { engine.executeOption(option, onCardID: card.id) } label: {
                            AnswerRow(title: option.displayAction, detail: option.supportingText(fallback: card.detail ?? card.headline), pick: option.isRecommended,
                                      effect: option.effectLabel(live: card.liveGateID != nil || engine.replyDeliveryMode != .silentHook), compact: true)
                        }
                        .buttonStyle(Pressable(wide: true)).help(option.instruction(fallback: option.supportingText(fallback: card.headline)))
                    }
                }
            }
        }
        .surface(.card, inset: Space.l)
        .accessibilityIdentifier("pulse.question")
    }
}

/// A message Pulse wrote for a session, or a rule it wants to keep, with the exact words. Nothing happens before the click.
private struct PulseDraft: View {
    @ObservedObject var engine: WorkstreamEngine
    let card: MasterDecisionCard

    var body: some View {
        let yes = card.options.first { $0.kind == .reply || $0.kind == .updatePolicy }, isRule = yes?.kind == .updatePolicy
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.s) {
                if let agent = card.agent { AgentTagBadge(agent: agent, compact: true) }
                Text(card.headline).type(.small, .semibold).lineLimit(isRule ? nil : 2)
                Spacer(minLength: 0)
            }
            Text(verbatim: (isRule ? nil : yes?.instruction(fallback: "")) ?? card.detail ?? "").type(.body).textSelection(.enabled)
            if let error = engine.deliveryErrors[card.id] {
                Text(error).type(.small).foregroundStyle(Nocturne.caution)
            }
            if engine.pendingDeliveries.contains(card.id) {
                Text(T("正在发送…", "Sending…")).type(.small).foregroundStyle(Nocturne.secondary)
            } else if card.state == .pending, let yes {
                HStack(spacing: Space.s) {
                    PillButton(title: isRule ? yes.label : T("发送", "Send"), icon: isRule ? "checkmark" : "arrow.up", weight: .main) { engine.executeOption(yes, onCardID: card.id) }
                        .accessibilityIdentifier("pulse.draft.send")
                    PillButton(title: isRule ? T("不写入", "Don’t save") : T("不发送", "Don’t send")) { engine.dismissCard(card.id) }
                }
            } else {
                Text(StateName.shown(card.state == .expired ? "已过时" : MobileBridge.cardState(card.chosenOptionLabel))).type(.small).foregroundStyle(Nocturne.secondary)
            }
        }
        .surface(.card, inset: Space.l)
    }
}
