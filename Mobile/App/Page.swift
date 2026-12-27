import AVFoundation
import SwiftUI

/// One question or one conversation. The text is on top, what the user can do is under the thumb.
struct Page: View {
  enum Recipient { case session, pulse }
  enum Panel: Identifiable {
    case choice(Choice), pulse, history, receipt(UUID)
    var id: String {
      switch self {
      case .choice(let choice): "choice:\(choice.id)"
      case .pulse: "pulse"
      case .history: "history"
      case .receipt(let id): id.uuidString
      }
    }
  }
  let c: Client, p: Post
  @Binding var typing: Bool
  let turn: (Int) -> Void
  @State private var panel: Panel?
  @State private var stopID: String?
  @State private var voice = Voice()
  @State private var pageHeight = Space.none
  @State private var choicesHeight = Space.none
  @Environment(\.dynamicTypeSize) private var textSize
  /// Each recipient has its own field. A field that goes away only gives up its own focus, not that of the next one.
  @FocusState private var focus: Recipient?
  /// The card whose reply field talks to Pulse. Anything else on this page, and any other page, talks to the conversation.
  @State private var askedKey: String?
  /// The field is replaced when the recipient changes. Typing goes on in the new one once it is there.
  @State private var refocus = false
  /// A field under a sheet may not get the keyboard. It asks when the sheet is gone.
  @State private var drafting = false

  private var focused: Bool { focus != nil }
  private var asking: Bool { askedKey == p.key && c.canAsk(p) }
  private var words: String { asking ? c.question(p) : c.draft(p) }
  private var empty: Bool { words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  /// Words still being composed belong to the recipient they were typed for, also when it changes meanwhile.
  private func text(toPulse: Bool) -> Binding<String> {
    toPulse
      ? Binding(get: { c.question(p) }, set: { c.writeQuestion($0, about: p) })
      : Binding(get: { c.draft(p) }, set: { c.write($0, for: p) })
  }
  private func address(pulse: Bool) {
    guard pulse != asking else { return }
    refocus = focused
    askedKey = pulse ? p.key : nil
  }
  /// A question the Mac just took is not in its list yet.
  private var exchanges: [Exchange] {
    let taken = c.asks[p.key].flatMap { $0.stage == .accepted ? Exchange(Question: $0.text, Answer: nil) : nil }
    return (p.Answers ?? []) + (taken.map { [$0] } ?? [])
  }
  /// Just answered: show where the message is instead of the choices.
  private var answered: Sent? {
    guard p.pending, let message = c.message(for: p), message.settles || c.held?.key == p.key else { return nil }
    return message
  }

  /// Choices stay under the thumb while the text keeps at least half the page. On a small screen or with large
  /// text they follow the text instead, so neither is squeezed out.
  private var pinned: Bool { !textSize.isAccessibilitySize && choicesHeight <= pageHeight * PhonePage.choicesShare }

  var body: some View {
    VStack(alignment: .leading, spacing: Space.none) {
      sender.padding(.bottom, Space.s)
      ScrollViewReader { reader in
        ScrollView {
          VStack(alignment: .leading, spacing: Space.l) {
            story.contentShape(.rect).onTapGesture { focus = nil }
            if !pinned && !focused && answered == nil { choices }
          }.padding(.bottom, Space.xl)
        }
        .scrollIndicators(.hidden).scrollDismissesKeyboard(.immediately)
        .modifier(EdgeTurn(focus: $focus, turn: turn))
        // Whoever is asking wants to see the answer. Nobody else gets the text moved under their eyes.
        .onChange(of: exchanges) { if asking { withAnimation(Motion.page) { reader.scrollTo(Exchanges.last, anchor: .top) } } }
      }
      .frame(maxHeight: .infinity)
      .mask {
        VStack(spacing: 0) {
          Color.black
          LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: ControlSize.small)
        }
      }
      if let answered {
        ReceiptCard(message: answered) { panel = .receipt(answered.id) }
      } else {
        // The keyboard needs the room. The text being answered matters more than the other choices.
        if pinned && !focused && !p.answers.isEmpty {
          ScrollView { choices }.scrollIndicators(.hidden).scrollClipDisabled()
            .modifier(EdgeTurn(focus: $focus, turn: turn)).fixedSize(horizontal: false, vertical: true)
        }
        composer.padding(.top, Space.m)
      }
    }
    .phonePage().padding(.top, Space.s).padding(.bottom, Space.m)
    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if !focused { pageHeight = $0 } }
    .onChange(of: focused) { _, on in typing = on }
    .onChange(of: p.canReply) { if !p.canReply { voice.finish() } }
    .onChange(of: empty) { if empty { voice.note = nil } }
    // The receipt covers the button that stops a recording.
    .onChange(of: answered?.id) {
      voice.finish()
      askedKey = nil
    }
    .onDisappear { voice.finish() }
    .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in voice.finish() }
    // A phone call takes the microphone away. Keep what was said until then.
    .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification).receive(on: RunLoop.main)) { _ in voice.finish() }
    .sheet(item: $panel) {
      if drafting { focus = .session }
      drafting = false
    } content: { panel in
      switch panel {
      case .choice(let choice): ConfirmChoice(c: c, p: p, choice: choice)
      case .pulse:
        PulseSheet(c: c, p: p) {
          askedKey = nil
          drafting = true
        }
      case .history: History(c: c, group: p.group)
      case .receipt(let id): ReceiptSheet(c: c, id: id)
      }
    }
    .confirmationDialog(
      T("停止当前轮次？", "Stop this turn?"),
      isPresented: Binding(get: { stopID != nil }, set: { if !$0 { stopID = nil } }),
      titleVisibility: .visible, presenting: stopID
    ) { id in
      Button(T("确认停止", "Stop"), role: .destructive) {
        Task { _ = await c.send(p.host, ["Action": "stop", "ID": id]) }
      }
      Button(T("取消", "Cancel"), role: .cancel) {}
    }
  }

  private var sender: some View {
    HStack(spacing: Space.s) {
      PostIcon(post: p)
      Text(p.Agent).type(.body, .semibold).foregroundStyle(Nocturne.title).fixedSize()
      Text("/").foregroundStyle(Nocturne.faint).accessibilityHidden(true)
      Text(p.Project).foregroundStyle(Nocturne.secondary).lineLimit(1)
      Spacer(minLength: Space.s)
      // With large text the project's name needs the room more. The history still shows the time.
      if !textSize.isAccessibilitySize {
        Text(p.time, format: Calendar.current.isDateInToday(p.time) ? .dateTime.hour().minute() : .dateTime.month().day())
          .type(.small).monospacedDigit().foregroundStyle(Nocturne.faint).fixedSize()
      }
      Menu {
        Button(T("会话记录", "History"), systemImage: "clock.arrow.circlepath") { panel = .history }
          .accessibilityIdentifier("showHistory")
        if p.pending {
          Button(T("忽略本次提醒", "Set aside"), systemImage: "bell.slash") {
            Task { await c.setAside(p, remind: false) }
          }
          ForEach(p.extras) { extra in
            Button(extra.Label, systemImage: extra.Kind == "focus" ? "macwindow" : "xmark.circle") {
              panel = .choice(extra)
            }
          }
        }
      } label: {
        Image(systemName: "ellipsis").foregroundStyle(Nocturne.secondary).frame(width: ControlSize.touch, height: ControlSize.touch)
          .contentShape(.rect)
      }
      .padding(.trailing, -Space.m).accessibilityLabel(T("更多", "More")).accessibilityIdentifier("more")
    }
    .type(.body)
  }

  @ViewBuilder private var story: some View {
    VStack(alignment: .leading, spacing: Space.m) {
      if !p.pending {
        HStack(spacing: Space.xs) {
          if p.working { ProgressView().controlSize(.mini) }
          Text(p.stateLabel).type(.small)
            .foregroundStyle(p.failed || p.waitsOnMac ? Nocturne.alert : Nocturne.secondary)
            .accessibilityIdentifier("state")
        }
      }
      Text(p.heading).type(.question, .semibold).foregroundStyle(Nocturne.title).lineSpacing(Space.xs)
        .lineLimit(p.pending ? nil : 3).fixedSize(horizontal: false, vertical: true)
        .accessibilityAddTraits(.isHeader).accessibilityIdentifier("question")
      if let notice = p.Notice {
        Text(notice).type(.body).foregroundStyle(p.failed ? Nocturne.alert : Nocturne.warm)
      }
      if let asked = p.Asked, !asked.isEmpty, asked != p.heading {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
          Text(T("你", "You")).fontWeight(.semibold).foregroundStyle(Nocturne.secondary)
          Text(asked).foregroundStyle(Nocturne.secondary).lineLimit(4).textSelection(.enabled)
        }.type(.body)
      }
      if p.Quoted == false && p.pending {
        Text(T("没有收到原文，请到 Mac 上核对。", "The original text did not arrive. Check on the Mac."))
          .type(.body).foregroundStyle(Nocturne.faint)
      } else if p.words != p.State {
        Prose(p.words)
      }
      if let facts = p.Facts { FactsBox(facts: facts) }
      if p.gate {
        HStack(spacing: Space.s) {
          Orb(size: ControlSize.compact, pose: .thinking)
          Text(T("Pulse 正在读这条回复。你可以先回答，不用等。", "Pulse is reading this. You can answer without waiting."))
        }.type(.body).foregroundStyle(Nocturne.secondary)
      } else if p.pending, let advice = p.Advice ?? p.pick?.Why {
        Button { panel = .pulse } label: {
          HStack(alignment: .top, spacing: Space.s) {
            Orb(size: ControlSize.compact, moves: false)
            (Text("Pulse  ").fontWeight(.semibold).foregroundStyle(Nocturne.warm)
              + Text(advice).foregroundStyle(Nocturne.pickTitle))
              .lineSpacing(Space.xs).multilineTextAlignment(.leading).padding(.top, Space.xs)
          }.type(.reading).frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(Pressable()).accessibilityHint(T("看依据和代价，或拟回复", "See reasons and costs, or draft a reply"))
        .accessibilityIdentifier("advice")
      }
      Exchanges(list: exchanges)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var choices: some View {
    VStack(spacing: Space.s) {
      ForEach(p.answers.prefix(3)) { choice in
        let pick = choice.Pick == true
        let detail = choice.Detail == choice.Label ? "" : choice.Detail ?? ""
        Button { panel = .choice(choice) } label: { AnswerRow(title: choice.Label, detail: detail, pick: pick) }
          .buttonStyle(Pressable(wide: true))
          .accessibilityLabel(choice.Label).accessibilityValue(detail)
          .accessibilityHint(pick ? T("Pulse 建议。点按查看全文", "Suggested by Pulse. Opens the full text") : T("点按查看全文", "Opens the full text"))
      }
    }
    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { choicesHeight = $0 }
  }

  @ViewBuilder private var composer: some View {
    VStack(alignment: .leading, spacing: Space.s) {
      if p.canReply, let access = p.Access, !access.isEmpty {
        Text(access).type(.small).foregroundStyle(Nocturne.warm).accessibilityIdentifier("access")
      }
      if c.offline(p.host) {
        Text(T("\(c.device(p.host)) 离线，暂时不能发送。草稿会保留。", "\(c.device(p.host)) is offline. Drafts are kept."))
          .type(.small).foregroundStyle(Nocturne.alert).accessibilityIdentifier("offline")
      }
      askLine
      voiceLine
      HStack(spacing: Space.s) {
        if p.canReply {
          field
        } else {
          Text(p.closedReason).type(.body).foregroundStyle(Nocturne.secondary)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, minHeight: ControlSize.touch, alignment: .leading)
        }
        if p.canStop {
          PillButton(title: T("停止", "Stop"), icon: "stop.fill", weight: .soft, tint: Nocturne.alert) { stopID = p.ID }
            .fixedSize().accessibilityIdentifier("stopTurn")
        }
        if p.pending && !focused {
          RoundButton(icon: "clock", label: T("15 分钟后提醒", "Remind me in 15 minutes"), tint: Nocturne.body, size: ControlSize.touch) {
            Task { await c.setAside(p, remind: true) }
          }
          .accessibilityIdentifier("later")
        }
      }
    }
  }

  /// Who hears the question, and what became of the last one. A problem also shows while replying, because the
  /// text it is about is out of sight then.
  @ViewBuilder private var askLine: some View {
    switch c.asks[p.key]?.stage {
    case .refused(let reason):
      Text(T("没有问成，文字留在「问 Pulse」里。\(reason)", "Not asked. Your text is kept under “Ask Pulse”. \(reason)"))
        .type(.small).foregroundStyle(Nocturne.alert).accessibilityIdentifier("askProblem")
    case .unsure:
      Text(T("不确定 Mac 有没有收到问题，文字留在「问 Pulse」里。如果收到了，问题会出现在上面。",
        "Not sure the Mac got your question. Your text is kept under “Ask Pulse”. If it arrived, it shows up above."))
        .type(.small).foregroundStyle(Nocturne.alert).accessibilityIdentifier("askProblem")
    case .sending, .accepted, nil: EmptyView()
    }
    if asking {
      Text(c.asks[p.key]?.stage == .sending
        ? T("正在交给 Mac…", "Handing it to the Mac…") : T("只问 Pulse，不发给会话", "Only Pulse sees this, not the session"))
        .type(.small).foregroundStyle(Nocturne.warm).accessibilityIdentifier("askNote")
    }
  }

  @ViewBuilder private var voiceLine: some View {
    switch voice.phase {
    case .recording(let since):
      TimelineView(.periodic(from: since, by: 1)) { context in
        Text(T("正在录音 \(VoiceClip.elapsed(from: since, to: context.date))，最长 2 分钟",
          "Recording \(VoiceClip.elapsed(from: since, to: context.date)), up to 2 minutes"))
          .type(.small).monospacedDigit().foregroundStyle(Nocturne.warm)
      }.accessibilityIdentifier("voiceLine")
    case .writing:
      Text(T("正在转写…", "Writing it down…")).type(.small).foregroundStyle(Nocturne.secondary).accessibilityIdentifier("voiceLine")
    case .idle, .starting:
      if let note = voice.note {
        Text(note).type(.small).foregroundStyle(Nocturne.secondary).accessibilityIdentifier("voiceLine")
      }
    }
  }

  @ViewBuilder private var microphone: some View {
    if voice.phase == .writing {
      ProgressView().tint(Nocturne.secondary).frame(width: ControlSize.touch, height: ControlSize.touch)
        .accessibilityLabel(T("正在转写", "Writing it down"))
    } else {
      RoundButton(
        icon: voice.recording ? "stop.fill" : "mic", label: voice.recording ? T("停止录音", "Stop recording") : T("语音", "Dictate"),
        role: voice.recording ? .option(pick: true) : .quiet, tint: voice.recording ? Nocturne.pickTitle : Nocturne.secondary,
        size: ControlSize.touch
      ) {
        if voice.recording { return voice.finish() }
        // The words go to whoever was chosen when the recording started.
        let toPulse = asking
        Task {
          do {
            try await voice.start(c, host: p.host) { c.dictate($0, for: p, toPulse: toPulse) }
          } catch { c.error = error.localizedDescription }
        }
      }
      .accessibilityIdentifier("dictate")
    }
  }

  /// Picks who gets the words.
  private var recipient: some View {
    Menu {
      Button(T("回复 \(p.Agent)", "Reply to \(p.Agent)"), systemImage: "arrowshape.turn.up.left") { address(pulse: false) }
      Button(
        c.canAsk(p) ? T("问 Pulse（不发给会话）", "Ask Pulse (not sent to the session)")
          : T("问 Pulse（要先更新 Mac 上的 Agent Pulse）", "Ask Pulse (update Agent Pulse on the Mac first)"),
        systemImage: "questionmark.bubble"
      ) { address(pulse: true) }
      .disabled(!c.canAsk(p))
    } label: {
      HStack(spacing: Space.xs) {
        Image(systemName: asking ? "questionmark.bubble" : "arrowshape.turn.up.left").type(.body)
        if asking && !textSize.isAccessibilitySize { Text("Pulse").type(.small, .semibold).fixedSize() }
        Image(systemName: "chevron.down").type(.micro, .semibold)
      }
      .foregroundStyle(asking ? Nocturne.warm : Nocturne.secondary)
      .pill(.raised, height: ControlSize.touch, inset: Space.m)
    }
    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    .accessibilityLabel(T("发送对象", "Send to")).accessibilityValue(asking ? "Pulse" : p.Agent).accessibilityIdentifier("recipient")
  }

  /// The button at its end sits as far from the top and bottom as from the side, and is round like the field.
  private var field: some View {
    HStack(alignment: .bottom, spacing: Space.xs) {
      if p.askable { recipient }
      TextField(
        asking ? T("问依据、代价或范围…", "Ask Pulse…") : T("回复 \(p.Agent)…", "Reply to \(p.Agent)…"),
        text: text(toPulse: asking), axis: .vertical)
        .type(.reading).foregroundStyle(Nocturne.title).lineLimit(1...4).focused($focus, equals: asking ? .pulse : .session)
        .onAppear {
          if refocus { focus = asking ? .pulse : .session }
          refocus = false
        }
        .id(asking)
        .padding(.leading, p.askable ? Space.xs : Space.m).padding(.vertical, Space.s).frame(minHeight: ControlSize.touch)
        .accessibilityIdentifier("reply")
      microphone
      if !empty && !voice.recording {
        // Words still on their way belong to this message.
        SendButton(label: asking ? T("问 Pulse", "Ask Pulse") : T("发送", "Send"), ready: !c.busy && !c.offline(p.host) && voice.phase != .writing, size: ControlSize.touch) {
          let (text, toPulse) = (words, asking)
          focus = nil
          Task { if toPulse { await c.ask(text, about: p) } else { await c.say(text, to: p) } }
        }
        .accessibilityIdentifier("sendReply")
      }
    }
    .fieldSurface(focused: focused, height: ControlSize.touch + Space.xs * 2, inset: Space.xs)
  }
}

/// Long text scrolls first. A swipe that starts at its edge and pulls past it turns the page.
struct EdgeTurn: ViewModifier {
  var focus: FocusState<Page.Recipient?>.Binding
  let turn: (Int) -> Void
  /// Which edges this swipe started from. Nil when it only put the keyboard away.
  @State private var start: (top: Bool, bottom: Bool)?
  func body(content: Content) -> some View {
    content.scrollBounceBehavior(.always).onScrollPhaseChange { old, new, context in
      let box = context.geometry
      let offset = box.contentOffset.y + box.contentInsets.top
      let end = max(box.contentSize.height + box.contentInsets.top + box.contentInsets.bottom - box.containerSize.height, 0)
      if new == .interacting {
        start = focus.wrappedValue != nil ? nil : (offset <= 2, offset >= end - 2)
        focus.wrappedValue = nil
      } else if old == .interacting, let from = start {
        start = nil
        let flick = abs(context.velocity?.dy ?? 0) > 500
        let pull: CGFloat = flick ? 12 : 44
        if from.bottom, offset - end > pull { turn(1) } else if from.top, -offset > pull { turn(-1) }
      }
    }
  }
}

/// Stands where the choices were until the page turns.
struct ReceiptCard: View {
  let message: Sent
  let action: () -> Void
  var body: some View {
    TimelineView(.periodic(from: message.time, by: 1)) { context in
      Button(action: action) {
        VStack(alignment: .leading, spacing: Space.xs) {
          Text(message.text).type(.reading).foregroundStyle(Nocturne.body).lineLimit(4)
            .multilineTextAlignment(.leading)
          HStack {
            Text(message.title(at: context.date)).foregroundStyle(message.color(at: context.date))
              .accessibilityIdentifier("sentStatus")
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(Nocturne.faint)
          }.type(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading).surface(.card, inset: Space.l)
      }.buttonStyle(Pressable(wide: true))
    }
  }
}
