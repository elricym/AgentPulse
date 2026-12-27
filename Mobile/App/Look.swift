import SwiftUI

extension Post {
  var mark: AgentMark? { AgentMark(name: Agent) }
  var stateLabel: String { StateName.shown(State) }
  var time: Date { Date(timeIntervalSince1970: Time) }
  var closedReason: String {
    switch State {
    case "正在发送", "已送达", "正在处理":
      T("\(Agent) 正在处理，完成后可以回复", "\(Agent) is working. You can reply when it finishes.")
    case "等你在 Mac 上确认":
      T("\(Agent) 在等你确认，请到 Mac 上处理", "\(Agent) is waiting for you on the Mac.")
    case "上一轮未完成", "结果未确认": T("请先到 Mac 上查看这条会话", "Check this conversation on the Mac first.")
    case "正在停止", "同步中": stateLabel + "…"
    default: T("请在 Mac 上继续这条会话", "Continue this conversation on the Mac.")
    }
  }
}

/// The agent of a card, or a neutral circle when a newer Mac names one this phone does not know.
struct PostIcon: View {
  let post: Post
  var body: some View {
    if let mark = post.mark { AgentIcon(mark) } else {
      Image(systemName: "circle.dotted").type(.body, .semibold).foregroundStyle(Nocturne.secondary)
    }
  }
}

extension Sent {
  func title(at now: Date = .now) -> String {
    switch stage(at: now) {
    case .sending: T("正在发送到 Mac…", "Sending to the Mac…")
    case .accepted: T("Mac 已收到，正在投递…", "The Mac has it. Delivering…")
    case .delivered: T("已送到会话", "Delivered")
    case .queued: T("已排队", "Queued")
    case .failed: T("没有送到会话", "Not delivered")
    case .unconfirmed: T("送达未确认，请勿重复发送", "Not confirmed. Do not resend yet.")
    }
  }
  func detail(at now: Date = .now) -> String {
    switch stage(at: now) {
    case .sending: T("还没有得到 Mac 的回应。", "The Mac has not answered yet.")
    case .accepted: T("还没有确认会话收到这条消息。", "The conversation has not confirmed it yet.")
    case .delivered:
      T("消息已进入会话，尚未收到任务完成回执。", "The conversation has it. Nothing says the work is done yet.")
    case .queued: T("\(agent) 完成当前任务后会处理。", "\(agent) will take it after its current turn.")
    case .failed:
      (reason.isEmpty ? "" : reason + "\n")
        + T("消息没有进入会话，文字已保留。", "It did not reach the conversation. Your text is kept.")
    case .unconfirmed:
      (reason.isEmpty ? "" : reason + "\n")
        + T("可能已经送达。先看会话记录，再决定是否重发。", "It may have arrived. Check the history before sending again.")
    }
  }
  func color(at now: Date = .now) -> Color {
    switch stage(at: now) {
    case .failed, .unconfirmed: Nocturne.alert
    case .delivered: Nocturne.settled
    default: Nocturne.warm
    }
  }
}

/// The brand ring. It rests when motion is reduced or the app is not in front.
struct Orb: View {
  var size: CGFloat
  var pose = NocturneRing.Pose.calm
  var moves = true
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.scenePhase) private var phase
  var body: some View {
    let still = !moves || reduceMotion || phase != .active
    TimelineView(.animation(minimumInterval: 1 / 30, paused: still)) { context in
      let turn = pose == .thinking ? 3.2 : 6
      let seconds = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: turn)
      Canvas { canvas, box in
        NocturneRing.draw(in: canvas, size: box, phase: still ? 0 : seconds / turn * 2 * .pi, pose: pose)
      }
    }
    .frame(width: size, height: size).accessibilityHidden(true)
  }
}

/// Conversation text with its headings, lists and code kept apart.
struct Prose: View {
  enum Block { case text(String), heading(String), item(String, String), code(String) }
  let blocks: [Block]
  init(_ text: String) { blocks = Self.split(text) }

  var body: some View {
    VStack(alignment: .leading, spacing: Space.s) {
      ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
        switch block {
        case .text(let text): line(text)
        case .heading(let text): line(text).fontWeight(.semibold).foregroundStyle(Nocturne.title)
        case .item(let mark, let text):
          HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Text(mark).foregroundStyle(Nocturne.faint).monospacedDigit()
            line(text)
          }
        case .code(let text):
          ScrollView(.horizontal) { Text(text).type(.small, design: .monospaced) }
            .scrollIndicators(.hidden).surface(.facts)
        }
      }
    }
    .type(.reading).foregroundStyle(Nocturne.body).lineSpacing(Space.xs).textSelection(.enabled)
  }
  private func line(_ text: String) -> Text {
    let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    return Text((try? AttributedString(markdown: text, options: options)) ?? AttributedString(text))
  }

  static func split(_ text: String) -> [Block] {
    var blocks = [Block]()
    var lines = [String]()
    var code: [String]?
    func flush() {
      let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
      if !text.isEmpty { blocks.append(.text(text)) }
      lines = []
    }
    for line in text.components(separatedBy: "\n") {
      let bare = line.trimmingCharacters(in: .whitespaces)
      if bare.hasPrefix("```") {
        if let done = code {
          blocks.append(.code(done.joined(separator: "\n")))
          code = nil
        } else {
          flush()
          code = []
        }
      } else if code != nil {
        code?.append(line)
      } else if bare.isEmpty {
        flush()
      } else if let match = bare.wholeMatch(of: #/#{1,6}\s+(.+)/#) {
        flush()
        blocks.append(.heading(String(match.1)))
      } else if let match = bare.wholeMatch(of: #/([-*•]|\d{1,3}[.)])\s+(.+)/#) {
        flush()
        let mark = match.1.first?.isNumber == true ? String(match.1) : "•"
        blocks.append(.item(mark, String(match.2)))
      } else if bare.hasPrefix("|") {
        // Columns only line up in a fixed-width face.
        flush()
        if case .code(let rows)? = blocks.last, rows.hasPrefix("|") {
          blocks[blocks.count - 1] = .code(rows + "\n" + bare)
        } else {
          blocks.append(.code(bare))
        }
      } else {
        lines.append(line)
      }
    }
    flush()
    if let code, !code.isEmpty { blocks.append(.code(code.joined(separator: "\n"))) }
    return blocks
  }
}

/// What the user asked Pulse about a card and what it answered, oldest first.
struct Exchanges: View {
  static let last = "lastExchange"
  let list: [Exchange]
  var body: some View {
    ForEach(Array(list.enumerated()), id: \.offset) { index, item in
      VStack(alignment: .leading, spacing: Space.s) {
        (Text(T("问 Pulse  ", "To Pulse  ")).fontWeight(.semibold).foregroundStyle(Nocturne.warm)
          + Text(item.Question).foregroundStyle(Nocturne.pickTitle))
          .type(.body).textSelection(.enabled).accessibilityIdentifier("askedQuestion")
        if let answer = item.Answer {
          Prose(answer).accessibilityIdentifier("askedAnswer")
        } else {
          HStack(spacing: Space.s) {
            Orb(size: ControlSize.compact, pose: .thinking)
            Text(T("Pulse 还没有回答", "Pulse has not answered yet")).accessibilityIdentifier("askedWaiting")
          }.type(.body).foregroundStyle(Nocturne.secondary)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading).surface(.facts, inset: Space.m)
      .id(index == list.count - 1 ? Self.last : "exchange\(index)")
    }
  }
}

/// A sheet as tall as its content, with a title and a close button. Its content keeps the same distance to every edge.
struct Drawer<Content: View>: View {
  let title: String
  @ViewBuilder let content: Content
  @Environment(\.dismiss) private var dismiss
  @State private var height = Space.unit * 100
  /// The strip the system keeps free at the bottom, read before a keyboard can add to it.
  @State private var edge: CGFloat?
  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: Space.l) {
        HStack(spacing: Space.m) {
          Text(title).type(.title, .semibold).foregroundStyle(Nocturne.title).accessibilityAddTraits(.isHeader)
          Spacer(minLength: Space.none)
          RoundButton(icon: "xmark", label: T("关闭", "Close"), size: ControlSize.touch) { dismiss() }
        }
        content
      }
      .phonePage().padding(.vertical, PhonePage.inset)
      .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
    }
    .scrollBounceBehavior(.basedOnSize).scrollDismissesKeyboard(.interactively)
    // A detent does not count that strip. The sheet's own distance is already wider than it needs.
    .ignoresSafeArea(.container, edges: .bottom)
    .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { if edge == nil { edge = $0 } }
    .presentationDetents([.height(max(height - (edge ?? Space.none), PhonePage.button)), .large]).presentationDragIndicator(.visible)
    .presentationBackground(Nocturne.sheet)
  }
}

extension View {
  /// The side distance and the widest line of a page. Surfaces inside take their corners from it.
  func phonePage() -> some View {
    padding(.horizontal, PhonePage.inset).frame(maxWidth: PhonePage.widest).frame(maxWidth: .infinity)
      .container(radius: Radius.screen, inset: PhonePage.inset)
  }
}
