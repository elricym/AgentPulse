import SwiftUI

/// The lasting conversation with Pulse on one Mac. The regular list carries only its last line.
struct PulseTalk: Decodable {
  struct Line: Decodable, Identifiable {
    let ID, Text: String
    let Mine: Bool
    let Time: Double
    let About, Problem: String?
    let Drafts: [String]?
    let News: News?
    var id: String { self.ID }
    var time: Date { Date(timeIntervalSince1970: Time) }
  }
  /// What a session reported. Card is the open question it led to.
  struct News: Decodable {
    let Agent, Project, Title, State: String
    let Card: String?
  }
  /// The newest report, for the list.
  struct Report: Decodable {
    let Text: String
    let Time: Double
  }
  /// Reports that follow each other are shown together.
  struct Block: Identifiable {
    let id: String
    var news = [Line]()
    var line: Line?
  }
  var blocks: [Block] {
    var blocks = [Block]()
    for line in Lines ?? [] {
      if line.News == nil { blocks.append(Block(id: line.ID, line: line)) }
      else if blocks.last?.line == nil, !blocks.isEmpty { blocks[blocks.count - 1].news.append(line) }
      else { blocks.append(Block(id: "news-" + line.ID, news: [line])) }
    }
    return blocks
  }
  let Replying: Bool
  let Activity, Last, Answering: String?
  let Time: Double?
  /// What a session reported after that.
  let Report: Report?
  let Lines: [Line]?
}

/// Reads and writes that conversation while it is open. Nothing here reaches a session.
@MainActor @Observable final class PulseRoom {
  let host: String
  private let c: Client
  private(set) var talk: PulseTalk?
  /// Kept when the page or the app closes.
  var text: String {
    didSet { UserDefaults.standard.set(text.isEmpty ? nil : text, forKey: key) }
  }
  /// On its way to the Mac, and shown until the Mac lists it.
  private(set) var outgoing: String?
  private(set) var problem: String?
  private(set) var busy = false
  /// The messages that were there before one whose arrival is not known.
  private var before: Set<String>?
  private var key: String { "pulse-draft:" + host }
  /// Looks overlap with messages, so an answer counts only while nothing newer was asked.
  private var calls = 0
  private var shown = 0

  init(_ c: Client, host: String) {
    self.c = c
    self.host = host
    text = UserDefaults.standard.string(forKey: "pulse-draft:" + host) ?? ""
  }

  func look() async {
    guard !busy else { return }
    calls += 1
    let call = calls
    guard let news = try? await c.network.call(host, ["Action": "pulse", "Option": "news"]).Data?.Pulse, call > shown else { return }
    shown = call
    talk = news
    // Nobody knew whether the last message arrived. Now it is there.
    if let before, news.Lines?.contains(where: { $0.Mine && $0.Text == words && !before.contains($0.id) }) == true {
      (text, problem, self.before) = ("", nil, nil)
    }
  }
  var words: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

  func send() async {
    let message = words
    guard !message.isEmpty else { return }
    outgoing = message
    if await ask(["Action": "pulseSend", "Text": message]), words == message { text = "" }
    outgoing = nil
  }
  func stop() async { await ask(["Action": "pulseStop", "ID": talk?.Answering ?? ""]) }
  func retry(_ line: PulseTalk.Line) async { await ask(["Action": "pulseRetry", "ID": line.ID]) }

  @discardableResult private func ask(_ fields: [String: String]) async -> Bool {
    guard !busy else { return false }
    busy = true
    problem = nil
    before = nil
    defer { busy = false }
    do {
      let news = try await c.network.call(host, fields.merging(["Nonce": UUID().uuidString, "Option": "news"]) { $1 }).Data?.Pulse
      calls += 1
      shown = calls
      if let news { talk = news }
      return true
    } catch {
      calls += 1
      shown = calls
      if fields["Text"] != nil, !(error is Refusal) { before = Set((talk?.Lines ?? []).map(\.id)) }
      problem = error is Refusal ? T("没有发出，文字已保留。\(error.localizedDescription)", "Not sent. Your text is kept. \(error.localizedDescription)")
        : T("不确定 Mac 有没有收到，文字已保留。如果收到了，会出现在上面。", "Not sure the Mac got it. Your text is kept. If it arrived, it shows up above.")
      return false
    }
  }
}

/// Pulse stays above the list of sessions, once for every Mac that has this conversation.
struct PulseRows: View {
  let c: Client
  /// Goes to a question in Decisions.
  let decide: (Post) -> Void
  @State private var open: Host?
  private struct Host: Identifiable { let id: String }

  static func hosts(_ c: Client) -> [String] { c.peers.map(\.id).filter { c.feeds[$0]?.Pulse != nil } }
  static func shows(for filter: String) -> Bool {
    let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
    return query.isEmpty || "pulse".localizedCaseInsensitiveContains(query)
  }

  var body: some View {
    let hosts = Self.hosts(c)
    VStack(spacing: Space.s) {
      ForEach(hosts, id: \.self) { host in
        if let talk = c.feeds[host]?.Pulse {
          Button { open = Host(id: host) } label: {
            VStack(alignment: .leading, spacing: Space.s) {
              HStack(spacing: Space.s) {
                Orb(size: ControlSize.small, pose: talk.Replying ? .thinking : .calm)
                Text(hosts.count > 1 ? "Pulse · \(c.device(host))" : "Pulse").foregroundStyle(Nocturne.secondary).lineLimit(1)
                Spacer(minLength: Space.s)
                if let time = talk.Report?.Time ?? talk.Time {
                  Text(Date(timeIntervalSince1970: time), format: .dateTime.month(.defaultDigits).day().hour().minute())
                    .monospacedDigit().foregroundStyle(Nocturne.faint).fixedSize()
                }
              }.type(.small)
              Text(talk.Activity ?? talk.Report?.Text ?? talk.Last ?? T("问问所有项目现在怎么样", "Ask how all your projects are doing"))
                .type(.reading, .medium).foregroundStyle(Nocturne.title).lineLimit(2)
            }
            .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading).surface(.card, inset: Space.l)
          }
          .buttonStyle(Pressable(wide: true)).accessibilityIdentifier("pulseRow")
        }
      }
    }
    .fullScreenCover(item: $open) { PulsePage(c: c, room: PulseRoom(c, host: $0.id), decide: decide) }
  }
}

private struct PulsePage: View {
  let c: Client
  @State var room: PulseRoom
  let decide: (Post) -> Void
  @State private var voice = Voice()
  @FocusState private var typing: Bool
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var phase

  private var replying: Bool { room.talk?.Replying == true }

  var body: some View {
    VStack(spacing: Space.none) {
      header
      conversation
      composer.phonePage().padding(.vertical, Space.s)
    }
    .background(Nocturne.ground.ignoresSafeArea())
    .environment(\.locale, PulseLanguage.locale)
    .task(id: phase) {
      while phase == .active && !Task.isCancelled {
        await room.look()
        try? await Task.sleep(for: .seconds(replying ? 1.5 : 3))
      }
    }
    .onDisappear { voice.finish() }
  }

  private var header: some View {
    HStack(spacing: Space.s) {
      Button { dismiss() } label: {
        Image(systemName: "chevron.left").type(.heading).foregroundStyle(Nocturne.body).frame(width: ControlSize.touch, height: ControlSize.touch)
      }
      .buttonStyle(Pressable()).padding(.leading, -Space.m).accessibilityLabel(T("返回", "Back")).accessibilityIdentifier("pulseBack")
      VStack(alignment: .leading, spacing: Space.none) {
        Text(verbatim: "Pulse").type(.title, .semibold).foregroundStyle(Nocturne.title)
        Text(c.device(room.host)).type(.small).foregroundStyle(Nocturne.secondary).lineLimit(1)
      }
      Spacer(minLength: Space.s)
      Orb(size: ControlSize.regular, pose: replying ? .thinking : .calm)
    }
    .phonePage().padding(.vertical, Space.xs).dynamicTypeSize(...DynamicTypeSize.xxLarge)
  }

  private var conversation: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: Space.l) {
        let lines = room.talk?.Lines ?? []
        if room.talk == nil {
          ProgressView().frame(maxWidth: .infinity).padding(.top, Space.xxxl)
        } else if lines.isEmpty && room.outgoing == nil {
          suggestions
        }
        ForEach(room.talk?.blocks ?? []) { block in
          if !block.news.isEmpty {
            PulseReports(c: c, host: room.host, lines: block.news) { post in
              dismiss()
              decide(post)
            }
          }
          if let line = block.line { VStack(alignment: .leading, spacing: Space.s) {
            message(line.Text, mine: line.Mine, about: line.About, time: line.time)
            if let problem = line.Problem {
              HStack(spacing: Space.s) {
                Label(problem, systemImage: "exclamationmark.triangle").type(.body).foregroundStyle(Nocturne.alert).accessibilityIdentifier("pulseProblem")
                Spacer(minLength: Space.s)
                // Asking from a card starts on the card.
                if line.About == nil {
                  PillButton(title: T("重试", "Try again")) { Task { await room.retry(line) } }.fixedSize().disabled(replying || room.busy)
                }
              }
            }
            ForEach(line.Drafts ?? [], id: \.self) { PulseDraftCard(c: c, host: room.host, source: $0) }
          } }
        }
        if let outgoing = room.outgoing { message(outgoing, mine: true, about: nil, time: nil) }
        if replying {
          HStack(spacing: Space.s) {
            Orb(size: ControlSize.compact, pose: .thinking)
            Text(room.talk?.Activity ?? T("正在想…", "Thinking…")).lineLimit(2).accessibilityIdentifier("pulseActivity")
          }.type(.body).foregroundStyle(Nocturne.secondary)
        }
      }.phonePage().padding(.vertical, Space.m)
    }
    .defaultScrollAnchor(.bottom).scrollDismissesKeyboard(.interactively)
  }

  @ViewBuilder private func message(_ text: String, mine: Bool, about: String?, time: Date?) -> some View {
    let content = VStack(alignment: .leading, spacing: Space.s) {
      HStack(spacing: Space.s) {
        Text(mine ? T("你", "You") : "Pulse").fontWeight(.semibold).foregroundStyle(mine ? Nocturne.info : Nocturne.title)
        if let time {
          Text(time, format: .dateTime.month(.defaultDigits).day().hour().minute()).monospacedDigit().foregroundStyle(Nocturne.faint)
        } else {
          Text(T("正在交给 Mac…", "Handing it to the Mac…")).foregroundStyle(Nocturne.secondary)
        }
      }.type(.small)
      if let about { Text(T("关于「\(about)」", "About “\(about)”")).type(.small).foregroundStyle(Nocturne.secondary).lineLimit(2) }
      if mine {
        Text(text).type(.reading).foregroundStyle(Nocturne.title).textSelection(.enabled).accessibilityIdentifier("pulseQuestion")
      } else {
        Prose(text).accessibilityIdentifier("pulseAnswer")
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    if mine { content.surface(.tinted(Nocturne.info), inset: Space.m) } else { content }
  }

  private var suggestions: some View {
    VStack(alignment: .leading, spacing: Space.m) {
      Text(T("问问 Pulse", "Ask Pulse")).type(.title, .semibold).foregroundStyle(Nocturne.title)
      ForEach([T("现在有哪些事等我决定？", "What is waiting for me?"), T("今天各个项目有什么进展？", "What happened in each project today?")], id: \.self) { question in
        PillButton(title: question) {
          room.text = question
          Task { await room.send() }
        }
      }
    }.padding(.top, Space.xl)
  }

  private var composer: some View {
    let offline = c.offline(room.host)
    return VStack(alignment: .leading, spacing: Space.s) {
      if offline {
        Text(T("\(c.device(room.host)) 离线，暂时不能发送。草稿会保留。", "\(c.device(room.host)) is offline. Drafts are kept."))
          .type(.small).foregroundStyle(Nocturne.alert)
      }
      if let problem = room.problem { Text(problem).type(.small).foregroundStyle(Nocturne.alert).accessibilityIdentifier("pulseNotSent") }
      if let note = voice.note { Text(note).type(.small).foregroundStyle(Nocturne.secondary) }
      HStack(alignment: .bottom, spacing: Space.xs) {
        TextField(T("问 Pulse，或让它转告某个会话…", "Ask Pulse, or have it pass something on…"), text: $room.text, axis: .vertical)
          .type(.reading).foregroundStyle(Nocturne.title).lineLimit(1...5).focused($typing)
          .padding(.leading, Space.m).padding(.vertical, Space.s).frame(minHeight: ControlSize.touch).accessibilityIdentifier("pulseText")
        microphone
        if replying {
          RoundButton(icon: "stop.fill", label: T("停止", "Stop"), tint: Nocturne.alert, size: ControlSize.touch) { Task { await room.stop() } }
            .disabled(room.busy).accessibilityIdentifier("pulseStop")
        } else if !room.words.isEmpty && !voice.recording {
          SendButton(label: T("发送", "Send"), ready: !room.busy && !offline && voice.phase != .writing, size: ControlSize.touch) {
            typing = false
            Task { await room.send() }
          }.accessibilityIdentifier("pulseSend")
        }
      }
      .fieldSurface(focused: typing, height: ControlSize.touch + Space.xs * 2, inset: Space.xs)
    }
  }

  @ViewBuilder private var microphone: some View {
    if voice.phase == .writing {
      ProgressView().tint(Nocturne.secondary).frame(width: ControlSize.touch, height: ControlSize.touch).accessibilityLabel(T("正在转写", "Writing it down"))
    } else {
      RoundButton(icon: voice.recording ? "stop.fill" : "mic", label: voice.recording ? T("停止录音", "Stop recording") : T("语音", "Dictate"),
        role: voice.recording ? .option(pick: true) : .quiet, tint: voice.recording ? Nocturne.pickTitle : Nocturne.secondary, size: ControlSize.touch
      ) {
        if voice.recording { return voice.finish() }
        Task {
          do { try await voice.start(c, host: room.host) { room.text = VoiceTranscript.append($0, to: room.text) } }
          catch { voice.note = error.localizedDescription }
        }
      }
    }
  }
}

/// What sessions reported between two messages, one short row each. An open question leads to Decisions.
private struct PulseReports: View {
  let c: Client
  let host: String
  let lines: [PulseTalk.Line]
  let decide: (Post) -> Void
  @State private var all = false
  private static let listed = 3

  var body: some View {
    let quiet = lines.filter { $0.News?.Card == nil }.map(\.id)
    let hidden = all || quiet.count <= Self.listed ? [] : Set(quiet.dropLast(Self.listed))
    VStack(alignment: .leading, spacing: Space.s) {
      if !hidden.isEmpty {
        Button { all = true } label: {
          Label(T("更早的 \(hidden.count) 条会话动态", "\(hidden.count) earlier reports"), systemImage: "chevron.down").type(.small)
            .foregroundStyle(Nocturne.secondary).frame(minHeight: ControlSize.touch)
        }.buttonStyle(Pressable()).accessibilityIdentifier("pulseMoreNews")
      }
      ForEach(lines.filter { !hidden.contains($0.id) }) { line in
        if let news = line.News {
          if let source = news.Card, let post = c.all.first(where: { $0.host == host && $0.source == source && $0.pending }) {
            Button { decide(post) } label: { row(line, news, waiting: true).surface(.card, inset: Space.m) }
              .buttonStyle(Pressable(wide: true)).accessibilityHint(T("到「决策」里处理", "Opens it in Decisions")).accessibilityIdentifier("pulseWaiting")
          } else {
            row(line, news, waiting: false).padding(.horizontal, Space.m).accessibilityElement(children: .combine).accessibilityIdentifier("pulseReport")
          }
        }
      }
    }
  }

  private func row(_ line: PulseTalk.Line, _ news: PulseTalk.News, waiting: Bool) -> some View {
    VStack(alignment: .leading, spacing: Space.xs) {
      HStack(spacing: Space.s) {
        if let mark = AgentMark(name: news.Agent) { AgentIcon(mark, size: ControlSize.icon) }
        Text("\(news.Project) · \(news.Title)").foregroundStyle(Nocturne.secondary).lineLimit(1)
        Spacer(minLength: Space.s)
        Text(news.State).foregroundStyle(waiting ? Nocturne.warm : Nocturne.faint).fixedSize()
        if waiting { Image(systemName: "chevron.right").type(.caption).foregroundStyle(Nocturne.faint) }
      }.type(.small)
      Text(line.Text).type(waiting ? .reading : .body, waiting ? .medium : .regular).foregroundStyle(waiting ? Nocturne.title : Nocturne.body).lineLimit(waiting ? 3 : 2)
    }
    .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
  }
}

/// A message Pulse wrote for a session, or a rule it wants to keep, with the exact words. It is the same card as in Decisions.
private struct PulseDraftCard: View {
  let c: Client
  let host, source: String

  var body: some View {
    if let post = c.all.first(where: { $0.host == host && $0.source == source }) {
      let choice = post.choices.first { $0.isMessage || $0.isRule }, isRule = choice?.isRule == true
      // The receipt of this very card. Another card for the same session has its own.
      let sent = c.sent.last { $0.host == host && $0.source == source }
      VStack(alignment: .leading, spacing: Space.m) {
        Text(post.heading).type(.body, .semibold).foregroundStyle(Nocturne.title)
        if let choice { Text(choice.Text).type(.reading).foregroundStyle(Nocturne.body).textSelection(.enabled) }
        if post.pending, let choice, sent.map({ $0.failed }) ?? true {
          if let sent { Text(sent.detail()).type(.small).foregroundStyle(Nocturne.alert) }
          HStack(spacing: Space.s) {
            PillButton(title: isRule ? choice.Label : T("发送", "Send"), icon: isRule ? "checkmark" : "arrow.up", weight: .main) {
              Task {
                if isRule { _ = await c.send(host, ["Action": "option", "ID": post.ID, "Option": String(choice.Index)]) } else { await c.say(choice.Text, to: post, option: choice) }
              }
            }
              .accessibilityIdentifier("pulseDraftSend")
            if let no = post.choices.first(where: { $0.Kind == "dismiss" }) {
              PillButton(title: isRule ? no.Label : T("不发送", "Don’t send")) {
                Task { _ = await c.send(host, ["Action": "option", "ID": post.ID, "Option": String(no.Index)]) }
              }
            }
          }.disabled(c.busy || c.offline(host))
        } else {
          Text(sent?.title() ?? post.stateLabel).type(.small).foregroundStyle(sent?.color() ?? Nocturne.secondary).accessibilityIdentifier("pulseDraftState")
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading).surface(.card, inset: Space.l)
    }
  }
}
