import SwiftUI

/// What Pulse noticed, in the same groups as on the Mac. Each group starts with the newest.
struct InboxList: View {
  let c: Client
  let open: (Post) -> Void
  var body: some View {
    let inbox = c.inbox
    ScrollView {
      LazyVStack(alignment: .leading, spacing: Space.s) {
        if !inbox.waiting.isEmpty {
          GroupHeading(title: T("待确认", "Waiting for you"), count: inbox.waiting.count, color: Nocturne.warm)
          ForEach(inbox.waiting, id: \.key) { p in
            PostRow(post: p, note: p.pending ? (c.isLater(p) ? T("稍后", "Later") : nil) : p.stateLabel, tint: Nocturne.later, dated: true) { open(p) }
          }
        }
        RunningRows(posts: inbox.running, open: open)
        ForEach(inbox.past.byDay(\.time)) { day in
          GroupHeading(title: day.title, count: day.items.count, color: Nocturne.faint)
          ForEach(day.items, id: \.key) { p in
            PostRow(post: p, note: p.stateLabel, tint: p.failed ? Nocturne.alert : Nocturne.secondary) { open(p) }
          }
        }
      }.phonePage().padding(.vertical, Space.s)
    }
    .refreshable { await c.refresh() }
  }
}

/// Every conversation the Mac shares, the latest first.
struct SessionList: View {
  let c: Client
  @Binding var typing: Bool
  let open: (Post) -> Void
  @State private var filter = ""
  @FocusState private var focused: Bool
  var body: some View {
    let running = c.running.filter(matches)
    let rest = c.conversations.filter { !$0.working && matches($0) }
    VStack(spacing: Space.none) {
      search.phonePage().padding(.vertical, Space.s)
      if PulseRows.shows(for: filter) { PulseRows(c: c, decide: choose).phonePage().padding(.bottom, Space.s) }
      ScrollView {
        LazyVStack(alignment: .leading, spacing: Space.s) {
          RunningRows(posts: running, open: choose)
          ForEach(rest.byDay(\.time)) { day in
            GroupHeading(title: day.title, count: day.items.count, color: Nocturne.faint)
            ForEach(day.items, id: \.group) { p in
              let stuck = p.failed || p.waitsOnMac
              PostRow(post: p, note: stuck ? p.stateLabel : nil, tint: p.failed ? Nocturne.alert : Nocturne.warm) { choose(p) }
            }
          }
          if running.isEmpty && rest.isEmpty {
            Text(T("没有匹配的会话", "No matching sessions")).type(.body).foregroundStyle(Nocturne.secondary)
              .frame(maxWidth: .infinity).padding(.top, Space.xl)
          }
        }.phonePage().padding(.bottom, Space.s)
      }
      .scrollDismissesKeyboard(.immediately).refreshable { await c.refresh() }
    }
    .onChange(of: focused) { _, on in typing = on }
  }
  private func choose(_ p: Post) {
    focused = false
    open(p)
  }
  private func matches(_ p: Post) -> Bool {
    let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
    return query.isEmpty || [p.heading, p.Title, p.Project, p.Agent].contains { $0.localizedCaseInsensitiveContains(query) }
  }
  private var search: some View {
    HStack(spacing: Space.s) {
      Image(systemName: "magnifyingglass").foregroundStyle(Nocturne.secondary).accessibilityHidden(true)
      TextField(T("搜索会话或项目", "Search sessions or projects"), text: $filter).focused($focused)
        .foregroundStyle(Nocturne.title).submitLabel(.search).autocorrectionDisabled().textInputAutocapitalization(.never)
        .frame(minHeight: ControlSize.touch).accessibilityIdentifier("search")
      if !filter.isEmpty {
        Button { filter = "" } label: {
          Image(systemName: "xmark.circle.fill").foregroundStyle(Nocturne.secondary).frame(width: ControlSize.touch, height: ControlSize.touch)
        }.buttonStyle(Pressable()).padding(.trailing, -Space.m).accessibilityLabel(T("清空搜索", "Clear search"))
      }
    }
    .type(.reading).padding(.horizontal, Space.m).fieldSurface(focused: focused, height: ControlSize.touch, inset: Space.none)
  }
}

private struct RunningRows: View {
  let posts: [Post]
  let open: (Post) -> Void
  var body: some View {
    if !posts.isEmpty {
      GroupHeading(title: T("进行中", "Running"), count: posts.count, color: Nocturne.info)
      // The time of a running one moves with every step it takes, so it says nothing here.
      ForEach(posts, id: \.group) { p in PostRow(post: p, note: p.stateLabel, tint: Nocturne.info, busy: true) { open(p) } }
    }
  }
}

private struct GroupHeading: View {
  let title: String
  let count: Int
  let color: Color
  var body: some View {
    HStack(spacing: Space.s) {
      Text(title).lineLimit(1)
      Text("\(count)").monospacedDigit()
      Rectangle().fill(color.opacity(0.2)).frame(height: Stroke.hair).accessibilityHidden(true)
    }
    .type(.small, .semibold).foregroundStyle(color).padding(.top, Space.s)
    .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader).accessibilityIdentifier("groupHeading")
  }
}

private struct PostRow: View {
  let post: Post
  var note: String?
  var tint = Nocturne.secondary
  var busy = false
  /// Not under a heading that names the day.
  var dated = false
  let action: () -> Void
  private var clock: Date.FormatStyle {
    dated && !Calendar.current.isDateInToday(post.time) ? .dateTime.month(.defaultDigits).day().hour().minute() : .dateTime.hour().minute()
  }
  var body: some View {
    Button(action: action) {
      VStack(alignment: .leading, spacing: Space.s) {
        HStack(spacing: Space.s) {
          PostIcon(post: post)
          Text(post.Project).foregroundStyle(Nocturne.secondary).lineLimit(1)
          Spacer(minLength: Space.s)
          if busy { ProgressView().controlSize(.mini) }
          if let note { Text(note).foregroundStyle(tint).lineLimit(1) }
          if !busy {
            Text(post.time, format: clock).monospacedDigit().foregroundStyle(Nocturne.faint).fixedSize()
          }
        }.type(.small)
        Text(post.heading).type(.reading, .medium).foregroundStyle(Nocturne.title).lineLimit(2)
        if !post.preview.isEmpty {
          Text(post.preview).type(.body).foregroundStyle(Nocturne.secondary).lineLimit(2)
        }
      }
      .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading).surface(.card, inset: Space.l)
    }
    .buttonStyle(Pressable(wide: true)).accessibilityIdentifier("postRow")
  }
}

extension Post {
  /// The start of the text on one line, without the marks of headings, quotes and code.
  var preview: String {
    guard words != State, words != heading else { return "" }
    let lines = words.prefix(600).split(separator: "\n").map { line in
      line.trimmingCharacters(in: .whitespaces).drop { "#> ".contains($0) }
    }
    return lines.filter { !$0.isEmpty && !$0.hasPrefix("```") }.prefix(4).joined(separator: " ")
      .replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
  }
}
