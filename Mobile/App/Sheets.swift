import SwiftUI

/// Shows a tapped option in full. Nothing leaves the phone before the confirm button.
struct ConfirmChoice: View {
  let c: Client, p: Post, choice: Choice
  @State private var text: String
  @FocusState private var focused: Bool
  @Environment(\.dismiss) private var dismiss
  init(c: Client, p: Post, choice: Choice) {
    self.c = c
    self.p = p
    self.choice = choice
    _text = State(initialValue: choice.Text)
  }

  private var title: String {
    switch choice.Kind {
    case "reply": T("确认发送", "Review message")
    case "focus": T("在 Mac 上打开", "Open on the Mac")
    case "dismiss": T("忽略这项", "Ignore this")
    case "update_policy": T("修改长期规则", "Change a standing rule")
    case "dispatch": T("复制到 Mac", "Copy to the Mac")
    default: T("确认", "Confirm")
    }
  }
  /// What it does to the Mac, said before it happens.
  private var effect: String {
    switch choice.Kind {
    case "reply":
      switch p.Route {
      case "background": T("在后台送到原会话，不切换 Mac 上的窗口。", "Sent in the background. No window changes on the Mac.")
      case "silentHook": T("通过会话通道送达，不切换 Mac 上的窗口。", "Sent through the session's channel. No window changes on the Mac.")
      default:
        T("若 \(p.Agent) 正在 Mac 上打开，投递时可能切换窗口。", "If \(p.Agent) is open on the Mac, its window may come forward.")
      }
    case "focus": T("Mac 会切到这条会话的窗口。", "The Mac switches to this conversation's window.")
    case "dismiss": T("只关闭这张卡片，不向会话发送消息。", "Closes this card. Nothing is sent to the conversation.")
    case "update_policy": T("规则会影响以后的自动处理。", "The rule affects what is handled automatically from now on.")
    case "dispatch": T("文字会放到 Mac 的剪贴板，不会自动发送。", "The text goes to the Mac's clipboard and is not sent.")
    default: ""
    }
  }

  var body: some View {
    Drawer(title: title) {
      VStack(alignment: .leading, spacing: Space.xs) {
        Text("\(p.Agent) · \(c.device(p.host))").type(.small).foregroundStyle(Nocturne.secondary)
        HStack(alignment: .firstTextBaseline) {
          Text(p.heading).type(.reading, .semibold).foregroundStyle(Nocturne.title).lineLimit(2)
          Spacer(minLength: Space.m)
          Text(p.Project).type(.small).foregroundStyle(Nocturne.secondary)
        }
        Text(choice.Label).type(.small).foregroundStyle(Nocturne.secondary)
      }
      Group {
        if choice.isMessage {
          TextField(T("消息", "Message"), text: $text, axis: .vertical).lineLimit(4...12).focused($focused)
        } else {
          Text(choice.Text).frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      .accessibilityIdentifier("choiceText")
      .type(.action).lineSpacing(Space.xs).foregroundStyle(Nocturne.title)
      .surface(choice.isMessage ? .field(focused: focused) : .facts, inset: Space.l)
      if !effect.isEmpty {
        Text(effect).type(.small).foregroundStyle(Nocturne.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      if c.offline(p.host) {
        Text(T("\(c.device(p.host)) 离线，暂时不能发送。", "\(c.device(p.host)) is offline."))
          .type(.small).foregroundStyle(Nocturne.alert)
      }
      PillButton(title: choice.isMessage ? T("发送", "Send") : title, weight: .warm, wide: true) { confirm() }
        .disabled(
          c.busy || c.offline(p.host)
            || (choice.isMessage && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        )
        .accessibilityIdentifier("confirmChoice")
      PillButton(title: T("取消", "Cancel"), tint: Nocturne.secondary, wide: true) { dismiss() }
    }
    .interactiveDismissDisabled(c.busy)
  }

  private func confirm() {
    focused = false
    if choice.isMessage {
      // The receipt follows it from here, and a failure puts the text back in the reply field.
      let (client, post, message, option) = (c, p, text, choice)
      dismiss()
      Task { await client.say(message, to: post, option: option) }
    } else {
      Task {
        _ = await c.send(p.host, ["Action": "option", "ID": p.ID, "Option": String(choice.Index)])
        dismiss()
      }
    }
  }
}

/// Explains the advice from what the Mac already sent. It asks nothing new and sends nothing.
struct PulseSheet: View {
  enum Question: CaseIterable { case effect, others, asked }
  let c: Client, p: Post
  let onDraft: () -> Void
  @State private var question: Question?
  @Environment(\.dismiss) private var dismiss

  private func title(_ question: Question) -> String {
    switch question {
    case .effect: p.pick.map { T("选「\($0.Label)」会做什么？", "What does “\($0.Label)” do?") } ?? T("各个选项会做什么？", "What does each option do?")
    case .others: T("其他方案有什么代价？", "What do the others cost?")
    case .asked: T("当时的要求是什么？", "What was asked for?")
    }
  }
  private func icon(_ question: Question) -> String {
    switch question {
    case .effect: "bubble"
    case .others: "square.3.layers.3d"
    case .asked: "list.clipboard"
    }
  }
  private func answer(_ question: Question) -> String {
    switch question {
    case .effect:
      let shown = p.pick.map { [$0] } ?? p.answers
      return shown.map { choice in
        let detail = choice.Detail ?? T("没有说明。", "Not stated.")
        return (shown.count > 1 ? choice.Label + T("：", ": ") : "") + detail
          + (choice.isMessage ? "\n" + T("发送原文：", "Sends: ") + choice.Text : "")
      }.joined(separator: "\n\n")
    case .others:
      let others = p.answers.filter { $0.Pick != true }
      if others.isEmpty { return T("没有其他方案。", "There are no others.") }
      return others.map { choice in
        let why = [choice.Why, choice.Detail].compactMap { $0 }.filter { !$0.isEmpty }.first
        return choice.Label + T("：", ": ") + (why ?? T("没有说明代价。", "No cost was given."))
      }.joined(separator: "\n\n")
    case .asked: return p.Asked ?? T("没有收到当时的要求。", "The original request did not arrive.")
    }
  }

  var body: some View {
    Drawer(title: "Pulse") {
      Orb(size: PhonePage.orb, pose: question == nil ? .calm : .listening).frame(maxWidth: .infinity)
      Text(
        T("待拍板 \(c.pending.count) 件，其中 \(c.later.count) 件已放到稍后。",
          "\(c.pending.count) waiting, \(c.later.count) set aside.")
      ).type(.body).foregroundStyle(Nocturne.secondary)
      Text(p.heading).type(.reading).foregroundStyle(Nocturne.title)
      VStack(alignment: .leading, spacing: Space.xs) {
        Text(question.map(title) ?? T("Pulse 建议", "Pulse suggests")).type(.small)
          .foregroundStyle(Nocturne.warm)
        Text(question.map(answer) ?? p.Advice ?? p.pick?.Why ?? "").type(.reading).lineSpacing(Space.xs)
          .foregroundStyle(Nocturne.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("pulseAnswer")
      }
      VStack(spacing: Space.s) {
        ForEach(Question.allCases, id: \.self) { item in
          Button { withAnimation(Motion.press) { question = item } } label: {
            HStack(spacing: Space.m) {
              Image(systemName: icon(item)).foregroundStyle(Nocturne.secondary).frame(width: ControlSize.compact)
              Text(title(item)).type(.reading, .medium).foregroundStyle(Nocturne.title)
                .multilineTextAlignment(.leading)
              Spacer(minLength: Space.s)
              Image(systemName: "chevron.right").type(.caption).foregroundStyle(Nocturne.faint)
            }.frame(minHeight: ControlSize.compact).surface(.choice(on: question == item))
          }.buttonStyle(Pressable(wide: true)).accessibilityAddTraits(question == item ? .isSelected : [])
        }
      }
      if let pick = p.pick, pick.isMessage {
        PillButton(title: T("按建议拟回复", "Draft from advice"), weight: .warm, wide: true) {
          c.add(pick.Text, for: p)
          dismiss()
          onDraft()
        }.accessibilityIdentifier("draftAdvice")
        Text(T("只填入回复框，由你修改和发送。", "Only fills the reply field. You edit and send it."))
          .type(.small).foregroundStyle(Nocturne.faint).frame(maxWidth: .infinity)
      }
    }
  }
}

struct ReceiptSheet: View {
  let c: Client, id: UUID
  @State private var history = false
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    Drawer(title: T("投递回执", "Delivery")) {
      if let message = c.sent.first(where: { $0.id == id }) {
        TimelineView(.periodic(from: .now, by: 1)) { context in
          VStack(alignment: .leading, spacing: Space.m) {
            Text("\(message.agent) · \(message.project) · \(c.device(message.host))")
              .type(.small).foregroundStyle(Nocturne.secondary)
            Text(message.text).type(.reading).lineSpacing(Space.xs).foregroundStyle(Nocturne.title)
              .textSelection(.enabled).accessibilityIdentifier("sentText")
            VStack(alignment: .leading, spacing: Space.xs) {
              Text(message.title(at: context.date)).type(.reading)
                .foregroundStyle(message.color(at: context.date)).accessibilityIdentifier("receiptStatus")
              Text(message.detail(at: context.date)).type(.body).foregroundStyle(Nocturne.secondary)
                .fixedSize(horizontal: false, vertical: true)
              if let now = c.all.first(where: {
                $0.group == message.group && ($0.native || $0.ID.hasPrefix("session:"))
              }) {
                Text(T("会话现在：", "Session now: ") + now.stateLabel).type(.body)
                  .foregroundStyle(Nocturne.secondary)
              }
            }
            // Only a message that surely did not arrive is offered again.
            if message.stage(at: context.date) == .failed,
              let post = c.pending.first(where: { $0.host == message.host && $0.source == message.source })
                ?? c.feed.first(where: { $0.group == message.group })
            {
              PillButton(title: T("重新编辑", "Edit again"), weight: .warm, wide: true) {
                if c.draft(post).isEmpty { c.write(message.text, for: post) }
                c.current = post.key
                c.selectedGroup = post.group
                dismiss()
              }
            }
          }
        }
        .onAppear { c.open(message) }
        PillButton(title: T("查看会话记录", "View history"), icon: "clock.arrow.circlepath", tint: Nocturne.secondary, wide: true) { history = true }
          .sheet(isPresented: $history) { History(c: c, group: message.group) }
      }
    }
  }
}

struct History: View {
  let c: Client, group: String
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    NavigationStack {
      ScrollView {
        LazyVStack(alignment: .leading, spacing: Space.l) {
          ForEach(c.all.filter { $0.group == group }) { item in
            VStack(alignment: .leading, spacing: Space.s) {
              HStack {
                Text(item.stateLabel)
                Spacer()
                Text(item.time, format: .dateTime.month().day().hour().minute())
              }.type(.small).foregroundStyle(Nocturne.faint)
              Text(item.native || item.State == "历史记录" ? item.Title : item.heading)
                .type(.reading, .semibold).foregroundStyle(Nocturne.title)
              Prose(item.words).accessibilityIdentifier("historyBody")
              Exchanges(list: item.Answers ?? [])
            }
            .frame(maxWidth: .infinity, alignment: .leading).surface(.card, inset: Space.l)
          }
        }.phonePage().padding(.vertical, PhonePage.inset)
      }
      .background(Nocturne.sheet)
      .navigationTitle(T("会话记录", "History")).navigationBarTitleDisplayMode(.inline)
      .toolbar { Button(T("完成", "Done")) { dismiss() } }
    }
    .presentationBackground(Nocturne.sheet)
  }
}

/// Every open question, what was set aside, and where each message from this phone got to.
struct AllItems: View {
  @Bindable var c: Client
  let onOpen: () -> Void
  @State private var receipt: UUID?
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    Drawer(title: T("全部事项", "All items")) {
      VStack(alignment: .leading, spacing: Space.l) {
        section(T("待拍板", "Needs you"), c.queue) { p in
          row(PostIcon(post: p), p.heading, "\(p.Agent) · \(p.Project)", p.key == c.current ? T("正在看", "On screen") : "") {
            c.current = p.key
            onOpen()
            dismiss()
          }
        }
        section(T("稍后", "Later"), c.later) { p in
          row(PostIcon(post: p), p.heading, "\(p.Agent) · \(p.Project) · \(reminder(p))", T("取回", "Bring back")) {
            c.takeBack(p.key)
            onOpen()
            dismiss()
          }
        }
        section(T("已处理与回执", "Handled"), c.sent.reversed()) { message in
          row(Image(systemName: "arrow.up.message").type(.body, .semibold).foregroundStyle(Nocturne.secondary), message.question, message.text, message.title(), message.color()) {
            receipt = message.id
          }.accessibilityIdentifier("receiptRow")
        }
        if c.queue.isEmpty && c.later.isEmpty && c.sent.isEmpty {
          Text(T("现在没有事项。", "Nothing here.")).type(.body).foregroundStyle(Nocturne.faint)
        }
      }
      AdvanceToggle(c: c).surface(.card, inset: Space.l)
    }
    .sheet(item: Binding(get: { receipt.map(Receipt.init) }, set: { receipt = $0?.id })) {
      ReceiptSheet(c: c, id: $0.id)
    }
  }
  private struct Receipt: Identifiable { let id: UUID }

  private func reminder(_ p: Post) -> String {
    guard let until = c.notes[p.key], until > 0 else { return T("不再提醒", "No reminder") }
    let time = Date(timeIntervalSince1970: until).formatted(.dateTime.hour().minute().locale(PulseLanguage.locale))
    return T("\(time) 回来", "Back at \(time)")
  }
  @ViewBuilder private func section<Item: Identifiable, Row: View>(
    _ title: String, _ items: [Item], @ViewBuilder row: @escaping (Item) -> Row
  ) -> some View {
    if !items.isEmpty {
      SectionCard(title: "\(title) · \(items.count)") {
        ForEach(items) { item in
          RowLine()
          row(item)
        }
      }
    }
  }
  private func row(
    _ icon: some View, _ title: String, _ detail: String, _ state: String,
    _ color: Color = Nocturne.warm, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: Space.m) {
        icon.frame(minWidth: ControlSize.compact)
        VStack(alignment: .leading, spacing: Space.xs) {
          Text(title).type(.reading, .medium).foregroundStyle(Nocturne.title).lineLimit(2)
          Text(detail).type(.small).foregroundStyle(Nocturne.secondary).lineLimit(1)
        }.multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
        // Short states keep one line. The long warning may wrap.
        Text(state).type(.small).foregroundStyle(color).multilineTextAlignment(.trailing)
          .fixedSize(horizontal: state.count < 14, vertical: false)
      }.frame(minHeight: ControlSize.touch)
    }.buttonStyle(Pressable(wide: true))
  }
}

struct Compose: View {
  let c: Client
  let onSubmit: () -> Void
  @State private var provider = "codex"
  @AppStorage("host") private var host = ""
  @State private var text = ""
  @State private var selectedProject = ""
  @FocusState private var focused: Bool
  @Environment(\.dismiss) private var dismiss
  private var native: Bool { c.feeds[host]?.Native == true }
  private var projects: [String] { c.feeds[host]?.Projects ?? [] }
  private var project: String {
    projects.contains(selectedProject) ? selectedProject : (projects.first ?? "")
  }
  var body: some View {
    Drawer(title: T("新任务", "New task")) {
      VStack(spacing: Space.xs) {
        row(T("目标设备", "Device"), c.device(host)) {
          Picker(T("目标设备", "Device"), selection: $host) { ForEach(c.peers) { Text($0.Name).tag($0.id) } }
        }
        RowLine()
        row(T("项目", "Project"), project) {
          Picker(T("项目", "Project"), selection: Binding(get: { project }, set: { selectedProject = $0 })) {
            ForEach(projects, id: \.self) { Text($0).tag($0) }
          }
        }
      }.surface(.card)
      if native {
        Picker("Agent", selection: $provider) {
          Text("Codex").tag("codex")
          Text("Claude").tag("claude")
        }.pickerStyle(.segmented).accessibilityIdentifier("provider")
      }
      TextEditor(text: $text).focused($focused).scrollContentBackground(.hidden).type(.action)
        .foregroundStyle(Nocturne.title).frame(height: Space.unit * 32)
        .surface(.field(focused: focused), inset: Space.s)
        .accessibilityIdentifier("prompt")
      Text(scope).type(.small).foregroundStyle(Nocturne.secondary)
        .fixedSize(horizontal: false, vertical: true)
      PillButton(title: T("发送到 Mac", "Send to the Mac"), weight: .warm, wide: true) {
        focused = false
        var command = ["Action": native ? "nativeNew" : "new", "Project": project, "Text": text]
        if native { command["Option"] = provider }
        Task {
          if await c.send(host, command) {
            onSubmit()
            dismiss()
          }
        }
      }
      .disabled(
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || project.isEmpty || c.busy
          || c.offline(host)
      )
      .accessibilityIdentifier("submit")
      // An alert under a sheet never shows, so a refusal has to appear here.
      if !c.error.isEmpty { Text(c.error).type(.small).foregroundStyle(Nocturne.alert) }
    }
    .onAppear {
      c.error = ""
      if c.offline(host) { host = c.peers.first { !c.offline($0.id) }?.id ?? "" }
    }
    .onDisappear { c.error = "" }
    .onChange(of: host) {
      provider = "codex"
      selectedProject = projects.first ?? ""
    }
    // The list follows recent use and keeps moving. Hold on to one project while writing.
    .onChange(of: projects, initial: true) {
      if !projects.contains(selectedProject) { selectedProject = projects.first ?? "" }
    }
  }
  private var scope: String {
    if !native { return T("Codex · 只读任务，不会改动项目文件", "Codex · read-only, project files stay as they are") }
    return provider == "codex"
      ? T("在 Mac 上用只读沙箱执行，可在 Codex 继续。", "Runs in a read-only sandbox on the Mac. Continue it in Codex.")
      : T("在 Mac 上启动 Claude Code。本次禁用工具，可在 Claude 继续。", "Starts Claude Code on the Mac without tools. Continue it in Claude.")
  }
  private func row<Options: View>(_ title: String, _ value: String, @ViewBuilder options: () -> Options) -> some View {
    Menu {
      options().pickerStyle(.inline)
    } label: {
      HStack {
        Text(title).foregroundStyle(Nocturne.secondary)
        Spacer()
        Text(value).foregroundStyle(Nocturne.title)
        Image(systemName: "chevron.up.chevron.down").type(.caption).foregroundStyle(Nocturne.faint)
      }.type(.reading).frame(minHeight: ControlSize.touch).contentShape(.rect)
    }
    .accessibilityLabel(title + ", " + value)
  }
}
