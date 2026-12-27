import SwiftUI

/// One decision at a time: what was asked, what came back, what Pulse suggests, and what each choice does.
struct FocusView: View {
    @ObservedObject var desk: FocusDesk
    @ObservedObject var engine: WorkstreamEngine
    @ObservedObject var store: StateStore
    let animated: Bool
    let onShowInbox: () -> Void
    let onVoiceSetup: () -> Void

    @FocusState private var fieldFocused: Bool
    @State private var explainsAdvice = false

    static let hPad = Space.l

    var body: some View {
        VStack(spacing: 0) {
            switch desk.queue.page {
            case .record:
                record
            case .result(let id):
                if let choice = desk.queue.choices.first(where: { $0.id == id }) { result(choice) } else { decide }
            case .decide:
                decide
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .container(radius: Radius.xxl, inset: Self.hPad)
        .onChange(of: desk.isEditing) { _, editing in fieldFocused = editing }
        .onChange(of: fieldFocused) { _, focused in desk.isEditing = focused }
        .onChange(of: desk.queue.current?.id) { _, _ in explainsAdvice = false }
    }

    // MARK: - Decide

    @ViewBuilder private var decide: some View {
        if let item = desk.queue.current {
            VStack(alignment: .leading, spacing: 0) {
                rail.padding(.bottom, Space.m)
                sourceRow(item).padding(.bottom, Space.s)
                FittingScroll(fits: $desk.bodyFits, tail: tail(item)) {
                    if desk.reading == .excerpt {
                        fullText(item)
                    } else if desk.reading == .payload {
                        payload(item)
                    } else {
                        story(item)
                    }
                }
                .id("\(item.id):\(desk.reading.map { "\($0)" } ?? "card")")
                if desk.reading == nil { advice(item).padding(.top, Space.m) }
                actions(item).padding(.top, Space.m)
                composer(item).padding(.top, Space.m)
                footer.padding(.top, Space.s)
            }
            .padding(.horizontal, Self.hPad)
            .padding(.bottom, Space.l)
        } else {
            quiet
        }
    }

    private var rail: some View {
        HStack(spacing: Space.m) {
            Text(Date(), format: .dateTime.month(.twoDigits).day(.twoDigits))
                .monospacedDigit()
            HStack(spacing: Space.xs) {
                ForEach(Array(desk.queue.steps.enumerated()), id: \.offset) { _, step in
                    Capsule().fill(color(of: step)).frame(height: Space.xs)
                }
            }
            .accessibilityHidden(true)
            Text(T("剩余 \(desk.queue.remaining) / \(desk.queue.round.count)", "Left \(desk.queue.remaining) / \(desk.queue.round.count)"))
                .monospacedDigit()
            if !desk.queue.snoozed.isEmpty {
                Button { desk.queue.page = .record } label: {
                    Text(T("稍后 \(desk.queue.snoozed.count)", "Later \(desk.queue.snoozed.count)")).monospacedDigit()
                }
                .buttonStyle(HoverHighlightTextStyle())
            }
        }
        .type(.label)
        .foregroundColor(Nocturne.faint)
    }

    private func color(of step: FocusQueue.Step) -> Color {
        switch step {
        case .past: return Nocturne.railPast
        case .current: return Nocturne.railCurrent
        case .waiting: return Nocturne.railRest
        case .later: return Nocturne.railLater
        }
    }

    private func topic(_ item: FocusItem) -> String? {
        let name = item.card.map(engine.sessionName(for:)) ?? item.attention.map(engine.sessionName(for:)) ?? ""
        return name.isEmpty || name == item.projectName ? nil : name
    }

    private func sourceRow(_ item: FocusItem) -> some View {
        HStack(spacing: Space.xs) {
            Text(item.projectName)
                .type(.small, .semibold)
                .foregroundColor(Nocturne.secondary)
                .fixedSize()
            if let topic = topic(item) {
                Text("/ " + topic)
                    .type(.small)
                    .foregroundColor(Nocturne.faint)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: Space.s)
            if item.card != nil {
                chip(T("原文摘录", "Original"), on: desk.reading == .excerpt) {
                    desk.reading = desk.reading == .excerpt ? nil : .excerpt
                }
                if !item.options.isEmpty {
                    chip(T("发送内容", "What is sent"), on: desk.reading == .payload) {
                        desk.reading = desk.reading == .payload ? nil : .payload
                    }
                }
            }
        }
    }

    private func chip(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        PillButton(title: title, weight: on ? .warm : .plain, tint: on ? nil : Nocturne.secondary, action: action).fixedSize()
    }

    /// Changes when something is added below the fold, so it scrolls into view.
    private func tail(_ item: FocusItem) -> String {
        let answers = engine.cardAnswers[item.card?.id ?? ""] ?? []
        let problem = item.card.flatMap { engine.deliveryErrors[$0.id] } ?? desk.problem ?? ""
        return answers.isEmpty && problem.isEmpty ? "" : "\(answers.count):\(answers.last?.answer?.count ?? 0):\(problem)"
    }

    private func story(_ item: FocusItem) -> some View {
        let excerpt = item.card.map { engine.resolvedSourceExcerpt(for: $0) } ?? item.attention?.evidence
        let words = PeekReadingDocument.inlineExcerpt(from: excerpt)
        return VStack(alignment: .leading, spacing: Space.m) {
            Text(MarkdownInlineRenderer.attributedString(item.title, fontSize: TypeSize.title.rawValue, weight: .semibold,
                                                         baseColor: Nocturne.title, boldColor: Nocturne.title, allowLinks: false))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("focus.title")

            if let asked = item.card?.userPrompt {
                quote(name: T("你", "You"), agent: nil, date: nil) {
                    Text(asked).lineLimit(4).type(.body).foregroundColor(Nocturne.body).lineSpacing(Space.xs)
                        .textSelection(.enabled)
                }
            }
            quote(name: item.agent?.displayName ?? "Pulse", agent: item.agent,
                  date: item.card?.eventCreatedAt ?? item.card?.createdAt ?? item.attention?.createdAt) {
                if let words {
                    ClampedBlock(limit: item.card?.facts == nil ? Space.unit * 43 : Space.unit * 20, onMore: { desk.reading = .excerpt }) {
                        MarkdownMessageView(text: words, fontSize: TypeSize.body.rawValue, textColor: Nocturne.body, boldColor: Nocturne.title,
                                            compact: true, expandsWidth: true)
                            .textSelection(.enabled)
                    }
                } else {
                    Text(T("没有收到原文，请打开原窗口核对。", "The original text did not arrive. Check the original window."))
                        .type(.small).foregroundColor(Nocturne.faint)
                }
            }
            if let facts = item.card?.facts { FactsBox(facts: facts) }
            ForEach(engine.cardAnswers[item.card?.id ?? ""] ?? []) { answer in
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text(answer.question).type(.small).foregroundColor(Nocturne.warm)
                    if let text = answer.answer {
                        MarkdownMessageView(text: text, fontSize: TypeSize.small.rawValue, textColor: Nocturne.body, boldColor: Nocturne.title, compact: true, expandsWidth: true)
                            .textSelection(.enabled)
                    } else {
                        Text(T("Pulse 正在想…", "Pulse is thinking…")).type(.small).foregroundColor(Nocturne.faint)
                    }
                }
            }
            if let problem = item.card.flatMap({ engine.deliveryErrors[$0.id] }) ?? desk.problem {
                Label(problem, systemImage: "exclamationmark.circle")
                    .type(.small)
                    .foregroundColor(Nocturne.alert)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("focus.problem")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func quote<Words: View>(name: String, agent: AgentKind?, date: Date?, @ViewBuilder words: () -> Words) -> some View {
        HStack(alignment: .top, spacing: Space.s) {
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack(spacing: Space.xs) {
                    if let agent {
                        AgentIcon(agent.mark, size: ControlSize.mark)
                    }
                    Text(name).type(.small, .semibold).foregroundColor(Nocturne.secondary)
                }
                if let date {
                    Text(date, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
                        .type(.caption, design: .monospaced).foregroundColor(Nocturne.faint)
                }
            }
            .frame(width: Space.unit * 21, alignment: .leading)
            words().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func advice(_ item: FocusItem) -> some View {
        if item.isInteractiveNativePrompt {
            HStack(spacing: Space.s) {
                PulseOrbView(mode: .needInput, size: ControlSize.small, animated: animated)
                Text(T("原生提问：点击下方选项或输入其他回答，将切回 Antigravity 自动点选提交。", "Native prompt: click an option or type another answer to select and submit in Antigravity."))
                    .type(.small).foregroundColor(Nocturne.secondary)
            }
        } else if item.isNativePrompt {
            HStack(spacing: Space.s) {
                PulseOrbView(mode: .needInput, size: ControlSize.small, animated: animated)
                Text(T("这是原客户端发起的原生提问，请打开原窗口选择选项。", "This is a native prompt from the app. Open its window to choose."))
                    .type(.small).foregroundColor(Nocturne.secondary)
            }
        } else if item.attention != nil && item.card == nil {
            HStack(spacing: Space.s) {
                PulseOrbView(mode: .working, tone: .brand, size: ControlSize.small, animated: animated)
                Text(T("Pulse 正在读这条回复。你可以先回答，不用等。", "Pulse is reading this. You can answer without waiting."))
                    .type(.small).foregroundColor(Nocturne.secondary)
            }
        } else if let card = item.card, let advice = card.advice ?? item.recommended?.basis {
            VStack(alignment: .leading, spacing: Space.s) {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { explainsAdvice.toggle() }
                } label: {
                    HStack(alignment: .top, spacing: Space.s) {
                        HStack(spacing: Space.xs) {
                            PulseOrbView(mode: .idle, tone: .brand, size: ControlSize.small, animated: animated)
                            Text(T("Pulse 建议", "Pulse")).type(.small, .semibold).foregroundColor(Nocturne.warm)
                        }
                        .fixedSize()
                        Text(advice).type(.small).foregroundColor(Nocturne.body).lineSpacing(Space.xs)
                            .multilineTextAlignment(.leading)
                            .lineLimit(explainsAdvice ? nil : 3)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, Space.xs)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(Pressable(wide: true))
                .help(T("看依据、代价，或追问", "See the reasons and costs, or ask"))
                if explainsAdvice { reasons(item) }
            }
        }
    }

    private func reasons(_ item: FocusItem) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            ForEach(item.options) { option in
                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                    Text(option.label).foregroundColor(option.isRecommended ? Nocturne.warm : Nocturne.secondary)
                        .frame(width: Space.unit * 38, alignment: .leading).lineLimit(2)
                    Text(option.basis ?? T("没有给出依据", "No reason given")).foregroundColor(option.basis == nil ? Nocturne.faint : Nocturne.body)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: Space.s) {
                if item.recommended?.kind == .reply {
                    chip(T("按建议拟回复", "Draft from advice"), on: false) { desk.draftFromAdvice() }
                }
                chip(T("追问 Pulse", "Ask Pulse"), on: false) {
                    desk.isAsking = true
                    desk.isEditing = true
                }
            }
            .padding(.top, Space.xs)
        }
        .type(.small)
        .padding(.leading, Space.xxl)
    }

    private func fullText(_ item: FocusItem) -> some View {
        let target = item.card.map {
            PeekReadingTarget.from(card: $0, sessionName: engine.sessionName(for: $0), evidence: engine.resolvedSourceExcerpt(for: $0),
                                   evidenceOrigin: engine.cardEvidenceOrigin(for: $0.id), transcriptPath: engine.resolvedTranscriptPath(for: $0))
        }
        let text = [target?.document.errorExcerpt, target?.document.body].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        return MarkdownMessageView(text: text.isEmpty ? T("没有收到原文。", "The original text did not arrive.") : text, fontSize: TypeSize.body.rawValue,
                                   textColor: Nocturne.body, boldColor: Nocturne.title, readingMode: true, expandsWidth: true)
            .textSelection(.enabled)
    }

    /// The exact text behind each choice, which can say more than its title.
    private func payload(_ item: FocusItem) -> some View {
        VStack(alignment: .leading, spacing: Space.m) {
            ForEach(item.options) { option in
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text(option.label).type(.small, .semibold)
                        .foregroundColor(option.isRecommended ? Nocturne.pickTitle : Nocturne.optionTitle)
                    Text(option.kind == .reply ? option.instruction(fallback: option.label) : option.supportingText(fallback: item.title))
                        .type(.small).foregroundColor(Nocturne.body).lineSpacing(Space.xs)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func actions(_ item: FocusItem) -> some View {
        VStack(spacing: Space.xs) {
            ForEach(Array(item.options.enumerated()), id: \.element.id) { index, option in
                FocusOptionButton(number: index + 1, option: option, fallback: item.card?.detail ?? item.title) { desk.choose(index) }
            }
            IgnoreButton(reason: item.dismissal?.label, pick: item.dismissal?.isRecommended == true) { desk.ignore() }
        }
    }

    // MARK: - Reply

    private func composer(_ item: FocusItem) -> some View {
        if item.isNativePrompt && !item.isInteractiveNativePrompt {
            return AnyView(
                HStack(spacing: Space.m) {
                    Spacer()
                    keyedAction(T("稍后处理", "Later"), icon: "clock", key: "S") { desk.snooze() }
                    keyedAction(T("打开原窗口", "Open window"), icon: "arrow.up.forward.square", key: "`") { desk.openWindow() }
                }
            )
        }
        let target = "focus:\(item.id)"
        let empty = desk.draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let name = item.agent?.displayName ?? "Agent"
        return AnyView(HStack(spacing: Space.m) {
            HStack(spacing: Space.s) {
                Menu {
                    Button(T("回复 \(name)", "Reply to \(name)")) { desk.isAsking = false }
                    Button(T("问 Pulse（不发给会话）", "Ask Pulse (not sent to the session)")) { desk.isAsking = true }
                        .disabled(item.card == nil)
                } label: {
                    HStack(spacing: Space.xs) {
                        Image(systemName: desk.isAsking ? "questionmark.bubble" : "arrowshape.turn.up.left").type(.caption)
                        Text(desk.isAsking ? "Pulse" : name).type(.small)
                        Image(systemName: "chevron.down").type(.micro, .semibold)
                    }
                    .foregroundColor(desk.isAsking ? Nocturne.warm : Nocturne.secondary)
                    .pill(.raised, height: ControlSize.medium)
                }
                .menuStyle(.button).buttonStyle(Pressable()).menuIndicator(.hidden).fixedSize()

                TextField(
                    desk.isAsking
                        ? T("问问依据、代价或范围…", "Ask about reasons, cost or scope…")
                        : (item.isInteractiveNativePrompt
                           ? T("其他回答（填入原生 Other）…", "Other answer…")
                           : T("自定义回复…", "Reply…")),
                    text: desk.draft,
                    axis: .vertical
                )
                    .textFieldStyle(.plain)
                    .type(.small)
                    .foregroundColor(Nocturne.title)
                    .lineLimit(1...4)
                    .focused($fieldFocused)
                    .onSubmit { desk.submit() }
                    .accessibilityIdentifier("focus.input")

                VoiceInputButton(target: target, text: desk.draft, size: ControlSize.medium, onNeedsSetup: onVoiceSetup, onInserted: { desk.isEditing = true })
                    .id(target)
                if !fieldFocused && empty { Keycap("R") }
                Button { desk.submit() } label: {
                    Image(systemName: "arrow.up")
                        .type(.label, .semibold)
                        .foregroundColor(empty ? Nocturne.faint : Nocturne.pickTitle)
                        .disc(.option(pick: !empty), size: ControlSize.medium)
                }
                .buttonStyle(Pressable())
                .disabled(empty || (desk.isAsking && engine.isMasterReplying))
                .accessibilityLabel(Text(desk.isAsking ? T("问 Pulse", "Ask Pulse") : T("发送给 \(name)", "Send to \(name)")))
                .accessibilityIdentifier("focus.send")
            }
            // The round ends of the menu and the send button follow the field's own ends.
            .fieldSurface(focused: fieldFocused, height: ControlSize.touch)

            keyedAction(T("稍后处理", "Later"), icon: "clock", key: "S") { desk.snooze() }
            keyedAction(T("打开原窗口", "Open window"), icon: "arrow.up.forward.square", key: "`") { desk.openWindow() }
        })
    }

    private func keyedAction(_ title: String, icon: String, key: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Space.xs) {
                Image(systemName: icon).type(.label)
                Text(title).type(.small)
                Keycap(key)
            }
            .fixedSize()
        }
        .buttonStyle(HoverHighlightTextStyle())
    }

    private var footer: some View {
        HStack {
            Toggle(isOn: $desk.advancesAfterChoice) {
                Text(T("连续决策", "Auto-advance")).type(.label).foregroundColor(Nocturne.secondary)
            }
            .toggleStyle(.switch).controlSize(.mini).tint(Nocturne.railCurrent)
            .pointingHandCursor()
            .help(T("选择后直接看下一件，不停在回执页", "Go straight to the next item after a choice"))
            Spacer()
            if desk.queue.lastSnoozed != nil {
                undoBanner
            } else {
                Text(route).type(.label).foregroundColor(Nocturne.faint).lineLimit(1)
            }
        }
        .frame(height: ControlSize.small)
    }

    /// What pressing a choice does to the user's screen, before they press it.
    private var route: String {
        if desk.queue.current?.isInteractiveNativePrompt == true {
            return T("经 Antigravity 原生提问弹窗点选提交，会切换窗口", "Selects and submits in Antigravity's native prompt, which will come forward")
        }
        if desk.queue.current?.isNativePrompt == true {
            return T("原生提问，需在原窗口作答", "Native prompt — answer in its own window")
        }
        if desk.isAsking { return T("只问 Pulse，不发给会话", "Only Pulse sees this") }
        switch engine.replyDeliveryMode {
        case .background:
            if desk.queue.current?.agent == .agy {
                return T("经 Antigravity 窗口发送，会切换窗口", "Sent through the Antigravity window, which will come forward")
            }
            return T("后台送到原会话", "Sent in the background")
        case .visibleChat: return T("经原窗口发送，可能切换窗口", "Sent through its window, which may come forward")
        case .silentHook: return T("通过会话通道送达", "Sent through the session's channel")
        }
    }

    @ViewBuilder private var undoBanner: some View {
        if desk.queue.lastSnoozed != nil {
            HStack(spacing: Space.m) {
                Text(T("已放到稍后，会话没有收到回复", "Set aside. Nothing was sent.")).foregroundColor(Nocturne.body)
                Button { withAnimation(.easeOut(duration: 0.18)) { desk.queue.undoSnooze() } } label: {
                    Text(T("撤销", "Undo")).fontWeight(.semibold).foregroundColor(Nocturne.pickTitle).contentShape(Rectangle())
                }
                .buttonStyle(Pressable(wide: true))
            }
            .type(.label)
            .transition(.opacity)
        }
    }

    private var quiet: some View {
        VStack(spacing: Space.m) {
            Spacer()
            PulseOrbView(mode: store.activeCount > 0 ? .working : .idle, tone: .brand, size: Space.unit * 24, animated: animated)
            Text(desk.queue.snoozed.isEmpty ? T("现在没有要你决定的事", "Nothing needs you right now")
                 : T("还有 \(desk.queue.snoozed.count) 件放在稍后", "\(desk.queue.snoozed.count) set aside for later"))
                .type(.heading, .semibold).foregroundColor(Nocturne.title)
            if store.activeCount > 0 {
                Text(T("\(store.activeCount) 个会话正在运行，有问题时会出现在这里。", "\(store.activeCount) running. Questions will show up here."))
                    .type(.small).foregroundColor(Nocturne.secondary)
            }
            HStack(spacing: Space.s) {
                if !desk.queue.isEmpty { warmButton(T("查看记录", "History"), icon: nil) { desk.queue.page = .record } }
                chip(T("打开 Inbox", "Open Inbox"), on: false, action: onShowInbox)
            }
            .padding(.top, Space.xs)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .overlay(alignment: .bottom) { undoBanner.padding(.bottom, Space.xl) }
    }

    private func warmButton(_ title: String, icon: String?, action: @escaping () -> Void) -> some View {
        PillButton(title: title, icon: icon, weight: .warm, action: action).fixedSize()
    }

    // MARK: - Result

    private func result(_ choice: FocusChoice) -> some View {
        let receipt = desk.receipt(for: choice)
        let card = engine.feedItems.first { $0.id == choice.id }
        let session = store.sessions.first { $0.id == card?.sessionID && $0.updatedAt >= choice.date }
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button { desk.queue.page = .record } label: {
                    Label(T("记录", "History"), systemImage: "arrow.left").type(.small)
                }
                .buttonStyle(HoverHighlightTextStyle())
                Spacer()
                warmButton(desk.queue.open.isEmpty ? T("完成", "Done") : T("继续下一件", "Next"), icon: "arrow.right") { desk.next() }
                    .accessibilityIdentifier("focus.next")
            }
            .padding(.bottom, Space.l)
            ScrollView {
                VStack(alignment: .leading, spacing: Space.m) {
                    Text(choice.projectName).type(.small, .semibold).foregroundColor(Nocturne.secondary)
                    Text(choice.title).type(.title, .semibold).foregroundColor(Nocturne.title)
                        .fixedSize(horizontal: false, vertical: true)
                    Rectangle().fill(Nocturne.railRest).frame(height: Stroke.hair).padding(.vertical, Space.xs)
                    Text(T("你的选择", "Your choice") + " · " + choice.date.formatted(date: .omitted, time: .shortened))
                        .type(.label).foregroundColor(Nocturne.warm)
                    Text(choice.label).type(.heading, .semibold).foregroundColor(Nocturne.title)
                        .fixedSize(horizontal: false, vertical: true)
                    if !choice.text.isEmpty, choice.text != choice.label {
                        Text(choice.text).type(.small).foregroundColor(Nocturne.body).lineSpacing(Space.xs)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .surface(.facts)
                    }
                    if !choice.unsent.isEmpty {
                        Text(T("没有发出的草稿", "Draft, not sent")).type(.label).foregroundColor(Nocturne.warm).padding(.top, Space.s)
                        Text(choice.unsent).type(.small).foregroundColor(Nocturne.body).lineSpacing(Space.xs)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(T("回执", "Receipt")).type(.label).foregroundColor(Nocturne.warm).padding(.top, Space.s)
                    HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                        Text(receipt.title).type(.body, .semibold).foregroundColor(receipt.color)
                            .fixedSize().accessibilityIdentifier("focus.receipt")
                        Text(receipt.detail).type(.small).foregroundColor(Nocturne.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let session {
                        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                            Text(T("会话现在", "Session now")).type(.small).foregroundColor(Nocturne.faint).fixedSize()
                            Text(session.status.displayLabel + " · " + session.displaySubtitle)
                                .type(.small).foregroundColor(Nocturne.body).lineLimit(3)
                        }
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: Space.l) {
                keyedAction(T("打开原窗口", "Open window"), icon: "arrow.up.forward.square", key: "`") { desk.openWindow() }
                if case .failed = receipt, !choice.text.isEmpty {
                    chip(T("复制文字", "Copy text"), on: false) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(choice.text, forType: .string)
                    }
                }
                Spacer()
            }
            .padding(.top, Space.m)
        }
        .padding(.horizontal, Self.hPad)
        .padding(.top, Space.xs)
        .padding(.bottom, Space.xl)
    }

    // MARK: - Record

    private var record: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text(T("决策记录", "Decision history")).type(.title, .semibold).foregroundColor(Nocturne.title)
                    Text(T("打开 Agent Pulse 以来的选择。更早的在 Inbox 里。", "Choices since Agent Pulse opened. Older ones are in the Inbox."))
                        .type(.label).foregroundColor(Nocturne.faint)
                }
                Spacer()
                warmButton(desk.queue.open.isEmpty ? T("返回", "Back") : T("继续决策", "Continue"), icon: "arrow.right") { desk.next() }
            }
            .padding(.bottom, Space.l)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Space.xs) {
                    group(T("已选择", "Chosen"), desk.queue.choices.reversed()) { choice in
                        let receipt = desk.receipt(for: choice)
                        RecordRow(agent: choice.agent, title: choice.title, source: choice.projectName + " · " + choice.date.formatted(date: .omitted, time: .shortened),
                                  detail: choice.label, state: receipt.title, color: receipt.color) { desk.queue.page = .result(choice.id) }
                    }
                    group(T("稍后", "Later"), desk.queue.snoozed) { item in
                        RecordRow(agent: item.agent, title: item.title, source: item.projectName, detail: item.card?.advice,
                                  state: T("取回", "Bring back"), color: Nocturne.later) { desk.queue.show(item.id) }
                    }
                    group(T("待决定", "Waiting"), desk.queue.open) { item in
                        RecordRow(agent: item.agent, title: item.title, source: item.projectName, detail: item.card?.advice,
                                  state: T("去看", "View"), color: Nocturne.warm) { desk.queue.show(item.id) }
                    }
                    if desk.queue.isEmpty {
                        Text(T("还没有记录。", "Nothing yet.")).type(.small).foregroundColor(Nocturne.faint).padding(.top, Space.xl)
                    }
                }
            }
        }
        .padding(.horizontal, Self.hPad)
        .padding(.top, Space.xs)
        .padding(.bottom, Space.l)
    }

    @ViewBuilder private func group<Item: Identifiable, Row: View>(_ title: String, _ items: [Item], @ViewBuilder row: @escaping (Item) -> Row) -> some View {
        if !items.isEmpty {
            Text("\(title) · \(items.count)").type(.label, .medium).foregroundColor(Nocturne.faint)
                .padding(.leading, Space.m).padding(.top, Space.s).padding(.bottom, Space.xs)
            ForEach(items) { row($0) }
        }
    }
}

private struct FocusOptionButton: View {
    let number: Int
    let option: MasterActionOption
    let fallback: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            AnswerRow(title: option.displayAction, detail: option.supportingText(fallback: fallback), key: "\(number)",
                      pick: option.isRecommended, hovered: hovered)
        }
        .buttonStyle(Pressable(wide: true))
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
        .help(option.kind == .reply ? option.instruction(fallback: option.label) : option.supportingText(fallback: fallback))
        .accessibilityIdentifier("focus.option.\(number)")
        .accessibilityHint(option.isRecommended ? Text(T("Pulse 建议", "Suggested by Pulse")) : Text(""))
    }
}

/// Always offered, and quieter than the answers above it.
private struct IgnoreButton: View {
    let reason: String?
    let pick: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.m) {
                Keycap("0", pick: pick)
                Text(T("不处理", "Leave it")).type(.small, .medium)
                    .foregroundColor(pick ? Nocturne.pickTitle : Nocturne.secondary).fixedSize()
                Text((reason.map { $0 + (PulseLanguage.isEnglish ? ". " : "。") } ?? "") + T("关闭这项，会话不会收到消息", "Close this. Nothing is sent."))
                    .type(.label).foregroundColor(pick ? Nocturne.pickDetail : Nocturne.faint)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: Space.s)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .surface(pick ? .option(pick: true) : .quiet, hovered: hovered)
        }
        .buttonStyle(Pressable(wide: true))
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
        .accessibilityIdentifier("focus.ignore")
    }
}

private struct RecordRow: View {
    let agent: AgentKind?
    let title: String
    let source: String
    let detail: String?
    let state: String
    let color: Color
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.m) {
                Group {
                    if let agent { AgentIcon(agent.mark, speaks: true) } else {
                        Image(systemName: "circle").type(.body, .semibold).foregroundColor(Nocturne.faint)
                    }
                }
                .frame(width: ControlSize.small)
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text(title).type(.body, .medium).foregroundColor(Nocturne.title).lineLimit(2)
                    Text(source).type(.label).foregroundColor(Nocturne.faint).lineLimit(1)
                    if let detail, !detail.isEmpty {
                        Text(detail).type(.small).foregroundColor(Nocturne.secondary).lineLimit(2)
                    }
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: Space.s)
                Text(state).type(.small).foregroundColor(color).fixedSize()
                Image(systemName: "chevron.right").type(.micro, .medium).foregroundColor(Nocturne.faint)
            }
            .surface(.quiet, hovered: hovered)
        }
        .buttonStyle(Pressable(wide: true))
        .onHover { hovered = $0 }
    }
}

/// Cuts long text at a fixed height and says how to read the rest.
private struct ClampedBlock<Content: View>: View {
    let limit: CGFloat
    let onMore: () -> Void
    @ViewBuilder let content: Content
    @State private var height: CGFloat = 0

    var body: some View {
        let cut = height > limit + Space.m
        VStack(alignment: .leading, spacing: Space.xs) {
            content
                .fixedSize(horizontal: false, vertical: true)
                .background(GeometryReader { box in
                    Color.clear.onAppear { height = box.size.height }.onChange(of: box.size.height) { _, new in height = new }
                })
                .frame(maxWidth: .infinity, maxHeight: cut ? limit : nil, alignment: .topLeading)
                .clipped()
                .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: cut ? 0.78 : 1),
                                             .init(color: cut ? .clear : .black, location: 1)], startPoint: .top, endPoint: .bottom))
            if cut {
                Button(action: onMore) { Text(T("展开原文", "Read all")).type(.label) }
                    .buttonStyle(HoverHighlightTextStyle())
            }
        }
    }
}

/// A scroll view that reports whether everything is already visible, and fades out at the bottom when it is not.
private struct FittingScroll<Content: View>: View {
    @Binding var fits: Bool
    let tail: String
    @ViewBuilder let content: Content
    @State private var overflows = false

    var body: some View {
        GeometryReader { outer in
            ScrollViewReader { reader in
                ScrollView {
                    VStack(spacing: 0) {
                        content
                        Color.clear.frame(height: overflows ? ControlSize.icon : 0).id("end")
                    }
                    .background(GeometryReader { inner in
                        Color.clear
                            .onAppear { measure(inner.size.height, outer.size.height) }
                            .onChange(of: inner.size.height) { _, height in measure(height, outer.size.height) }
                            .onChange(of: outer.size.height) { _, height in measure(inner.size.height, height) }
                    })
                }
                .scrollIndicators(.never)
                .onChange(of: tail) { _, new in
                    if !new.isEmpty { withAnimation(.easeOut(duration: 0.2)) { reader.scrollTo("end", anchor: .bottom) } }
                }
            }
            .mask(VStack(spacing: 0) {
                Color.black
                LinearGradient(colors: [.black, overflows ? .clear : .black], startPoint: .top, endPoint: .bottom).frame(height: ControlSize.icon)
            })
        }
    }

    /// The end spacer is not content: leave it out, or a body that just fits would flip back and forth.
    private func measure(_ content: CGFloat, _ room: CGFloat) {
        overflows = content - (overflows ? ControlSize.icon : 0) > room + 1
        fits = !overflows
    }
}
