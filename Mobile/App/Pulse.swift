import SwiftUI

@main struct Pulse: App {
  @State var client = Client()
  @Environment(\.scenePhase) var phase
  var body: some Scene {
    WindowGroup {
      Home(c: client).task(id: phase) {
        client.resume()
        while phase == .active && !Task.isCancelled {
          await client.refresh()
          try? await Task.sleep(for: .seconds(3))
        }
      }
    }
  }
}

struct Home: View {
  enum Place {
    case queue, inbox, sessions, devices
    var title: String {
      switch self {
      case .queue: T("决策", "Decisions")
      case .inbox: "Inbox"
      case .sessions: T("会话", "Sessions")
      case .devices: T("设备", "Devices")
      }
    }
  }
  enum Panel: Identifiable {
    case list, compose, receipt(UUID)
    var id: String { if case .receipt(let id) = self { id.uuidString } else { "\(self)" } }
  }
  @Bindable var c: Client
  @State private var place = Place.queue
  /// The conversation opened from a list. The list stays underneath and keeps its place.
  @State private var conversation: String?
  /// A new task was sent and the Mac has not listed its conversation yet.
  @State private var starting = false
  @State private var panel: Panel?
  @State private var typing = false
  @State private var down = true
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// Zero on a phone with a home button, where the dock needs its own distance to the edge.
  @State private var bottomEdge = Space.none

  private var lists: Bool { place == .inbox || place == .sessions }
  private var posts: [Post] {
    if place == .queue { return c.queue }
    guard lists, let conversation else { return [] }
    var seen = Set<String>()
    let listed = (place == .inbox ? c.inbox.all : c.running + c.conversations.filter { !$0.working })
      .map(\.group).filter { seen.insert($0).inserted }
    let heads = Dictionary(c.feed.map { ($0.group, $0) }, uniquingKeysWith: { first, _ in first })
    // One that left the list while being read stays open.
    return (seen.contains(conversation) ? listed : [conversation]).compactMap { heads[$0] }
  }
  private var ids: [String] { posts.map(name) }
  private func name(_ p: Post) -> String { lists ? p.group : p.key }
  private var at: Binding<String?> { lists ? $conversation : $c.current }
  private var index: Int { ids.firstIndex { $0 == at.wrappedValue } ?? 0 }

  var body: some View {
    VStack(spacing: 0) {
      header
      Strip(c: c) { panel = .receipt($0) }
      switch place {
      case .queue:
        if posts.isEmpty { quiet } else { pager }
      case .inbox:
        browser(empty: c.inbox.all.isEmpty) { InboxList(c: c, open: open) }
      case .sessions:
        browser(empty: c.conversations.isEmpty && PulseRows.hosts(c).isEmpty) { SessionList(c: c, typing: $typing, open: open) }
      case .devices: Devices(c: c)
      }
      if !typing { dock }
    }
    .background(Nocturne.ground.ignoresSafeArea())
    .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomEdge = $0 }
    .sheet(item: $panel) { panel in
      switch panel {
      case .list: AllItems(c: c) { go(.queue) }
      case .compose:
        Compose(c: c) {
          place = .sessions
          if c.selectedGroup != nil {
            conversation = nil
            starting = true
          }
        }
      case .receipt(let id): ReceiptSheet(c: c, id: id)
      }
    }
    .alert(
      "Agent Pulse",
      isPresented: Binding(get: { !c.error.isEmpty && panel == nil }, set: { if !$0 { c.error = "" } })
    ) {
      Button(T("好", "OK")) { c.error = "" }
    } message: {
      Text(c.error)
    }
    .onChange(of: place) { typing = false }
    .onChange(of: c.current) { _, now in if let held = c.held, now != held.key { c.held = nil } }
    // A new task or a sent message leads to its conversation once the Mac lists it.
    .onChange(of: c.feed.first { $0.group == c.selectedGroup }?.group, initial: true) { _, group in
      if let group {
        if conversation != nil || starting || panel?.id == Panel.compose.id { conversation = group }
        starting = false
        c.selectedGroup = nil
      }
    }
    // Last, so that sheets get it too.
    .environment(\.locale, PulseLanguage.locale)
  }

  private func go(_ target: Place) {
    place = target
    conversation = nil
    starting = false
  }
  /// A question is answered on its own page. Everything else opens as a conversation.
  private func open(_ p: Post) {
    if p.pending, c.queue.contains(where: { $0.key == p.key }) {
      go(.queue)
      c.current = p.key
    } else {
      conversation = p.group
    }
  }
  private func back() {
    typing = false
    conversation = nil
  }

  private func browser(empty: Bool, @ViewBuilder list: () -> some View) -> some View {
    let reading = !posts.isEmpty
    return ZStack {
      Group { if empty { quiet } else { list() } }
        .opacity(reading ? 0 : 1).allowsHitTesting(!reading).accessibilityHidden(reading)
      if reading {
        // The side margins take part, because that is where the swipe back starts.
        pager.contentShape(.rect).accessibilityAction(.escape, back)
          .simultaneousGesture(
            DragGesture(minimumDistance: Space.xl).onEnded {
              if $0.startLocation.x < Space.xxl, $0.translation.width > ControlSize.touch * 2 { back() }
            })
      }
    }
  }

  private var header: some View {
    VStack(spacing: Space.m) {
      HStack(spacing: Space.s) {
        if lists && !posts.isEmpty {
          Button(action: back) {
            Image(systemName: "chevron.left").type(.heading).foregroundStyle(Nocturne.body)
              .frame(width: ControlSize.touch, height: ControlSize.touch)
          }
          .buttonStyle(Pressable()).padding(.leading, -Space.m).accessibilityLabel(T("返回", "Back")).accessibilityIdentifier("back")
        } else {
          Orb(size: ControlSize.large, pose: c.refreshing && c.feeds.isEmpty ? .thinking : .calm)
        }
        Text(lists && !posts.isEmpty ? place.title : "Agent Pulse").type(.title, .semibold).foregroundStyle(Nocturne.title)
          .lineLimit(1).minimumScaleFactor(0.8)
        Spacer(minLength: Space.xs)
        if !posts.isEmpty {
          step("chevron.up", T("上一件", "Previous"), -1)
          Text("\(index + 1) / \(posts.count)").type(.small).monospacedDigit()
            .foregroundStyle(Nocturne.secondary).fixedSize().accessibilityIdentifier("position")
          step("chevron.down", T("下一件", "Next"), 1)
        }
        Button { panel = .list } label: {
          Image(systemName: "list.bullet").type(.heading).foregroundStyle(Nocturne.body)
            .frame(width: ControlSize.touch, height: ControlSize.touch)
        }
        .buttonStyle(Pressable()).padding(.trailing, -Space.m).accessibilityLabel(T("全部事项", "All items"))
        .accessibilityIdentifier("allItems")
      }
      if !posts.isEmpty {
        // Beyond this many the segments are too thin to read as a position.
        HStack(spacing: Space.xs) {
          let count = min(posts.count, 12)
          let current = posts.count <= 12 ? index : index * (count - 1) / max(posts.count - 1, 1)
          ForEach(0..<count, id: \.self) { i in
            Capsule().fill(i == current ? Nocturne.railCurrent : i < current ? Nocturne.railPast : Nocturne.railRest)
          }
        }.frame(height: Stroke.accent).accessibilityHidden(true)
      }
    }
    .phonePage().padding(.vertical, Space.xs)
    // Bars stay one line tall, as the system's do. Press and hold shows a large label.
    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
  }
  private func step(_ icon: String, _ label: String, _ by: Int) -> some View {
    let target = index + by
    return Button { turn(by) } label: {
      Image(systemName: icon).type(.small, .medium).foregroundStyle(Nocturne.body)
        .frame(width: Space.unit * 9, height: ControlSize.touch)
    }
    .buttonStyle(Pressable()).disabled(!ids.indices.contains(target))
    .accessibilityLabel(label).accessibilityShowsLargeContentViewer { Label(label, systemImage: icon) }
  }

  /// Only the page in front exists, so the keyboard can never uncover another question's buttons.
  private var pager: some View {
    let post = posts[index]
    let page = lists ? post.group : c.identity(post)
    return ZStack {
      Page(c: c, p: post, typing: $typing, turn: turn).id(page)
        .transition(.asymmetric(insertion: .offset(y: Space.unit * (down ? 10 : -10)).combined(with: .opacity), removal: .identity))
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
    .onChange(of: page) { typing = false }
    .onChange(of: ids, initial: true) { old, new in
      guard at.wrappedValue.map(new.contains) != true else { return }
      // The question on screen closed. The one after it moves up.
      guard let gone = at.wrappedValue.flatMap(old.firstIndex(of:)) else { return at.wrappedValue = new.first }
      at.wrappedValue = old.dropFirst(gone + 1).first(where: new.contains) ?? new.last(where: old.contains) ?? new.first
    }
  }
  private func turn(_ by: Int) {
    let target = index + by
    guard ids.indices.contains(target) else { return }
    down = by > 0
    withAnimation(reduceMotion ? nil : Motion.page) { at.wrappedValue = ids[target] }
  }

  private var quiet: some View {
    let ready = !c.feeds.isEmpty && c.status == "Running" && !c.reconnecting
    return VStack(spacing: Space.m) {
      Spacer()
      Orb(size: PhonePage.orb, pose: ready ? .calm : .thinking)
      Text(
        !ready ? T("等待连接", "Waiting to connect")
          : place == .inbox ? T("Inbox 里还没有内容", "Nothing in the Inbox")
          : place == .sessions ? T("还没有会话", "No sessions yet") : T("现在没有要你决定的事", "Nothing needs you right now")
      ).type(.title, .semibold).foregroundStyle(Nocturne.title)
      if !ready {
        Text(
          c.failures.values.first
            ?? (c.status == "Running"
              ? (c.peers.isEmpty ? T("等待同一账号下的接收器上线", "Waiting for a Mac on the same account") : T("已连接 Tailscale", "Connected to Tailscale"))
              : (c.status == "NeedsLogin" ? T("使用与接收器相同的账号", "Use the same account as the Mac") : c.statusLabel))
        ).type(.body).foregroundStyle(Nocturne.secondary).multilineTextAlignment(.center)
        Login(c: c)
        if c.slow || c.reconnecting { Reconnect(c: c) }
      } else if place == .queue && !c.later.isEmpty {
        PillButton(title: T("还有 \(c.later.count) 件放在稍后", "\(c.later.count) set aside"), tint: Nocturne.warm) { panel = .list }
      }
      Spacer()
    }.phonePage().frame(maxHeight: .infinity)
  }

  private var dock: some View {
    HStack(spacing: Space.m) {
      HStack(spacing: 0) {
        item(.queue, "square.3.layers.3d", badge: c.queue.count)
        item(.inbox, "tray")
        item(.sessions, "bubble.left.and.bubble.right")
        item(.devices, "desktopcomputer")
      }
      .padding(Space.xs).glassEffect(.regular, in: .capsule)
      Button { panel = .compose } label: {
        Image(systemName: "plus").type(.title).foregroundStyle(Nocturne.title).frame(width: PhonePage.dock, height: PhonePage.dock)
      }
      .buttonStyle(Pressable()).glassEffect(.regular.interactive(), in: .circle)
      .disabled(!c.peers.contains { !c.offline($0.id) })
      .accessibilityLabel(T("新任务", "New task")).accessibilityIdentifier("new")
    }
    .phonePage().padding(.top, Space.xs).padding(.bottom, bottomEdge > 0 ? Space.xs : Space.l)
    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
  }
  private func item(_ target: Place, _ icon: String, badge: Int = 0) -> some View {
    let on = place == target
    let title = target.title
    return Button { go(target) } label: {
      VStack(spacing: Space.xs) {
        Image(systemName: icon).type(.heading).frame(height: ControlSize.compact)
          .overlay(alignment: .topTrailing) {
            if badge > 0 {
              Text("\(badge)").type(.caption, .semibold).foregroundStyle(Nocturne.onTint)
                .padding(.horizontal, Space.xs).frame(minWidth: ControlSize.icon, minHeight: ControlSize.icon)
                .background(Nocturne.warm, in: .capsule).offset(x: Space.m, y: -Space.s)
            }
          }
        Text(title).type(.caption).lineLimit(1).minimumScaleFactor(0.8)
      }
      .foregroundStyle(on ? Nocturne.pickTitle : Nocturne.secondary)
      .frame(maxWidth: .infinity, minHeight: PhonePage.dock - Space.xs * 2)
      .background { if on { Capsule().fill(Nocturne.raised) } }
    }
    .buttonStyle(Pressable()).accessibilityLabel(title).accessibilityValue(badge > 0 ? "\(badge)" : "")
    .accessibilityAddTraits(on ? .isSelected : [])
    .accessibilityShowsLargeContentViewer { Label(title, systemImage: icon) }
  }
}

/// News about a message or a question set aside. Problems stay until opened, the rest leaves by itself.
struct Strip: View {
  let c: Client
  let onOpen: (UUID) -> Void
  var body: some View {
    TimelineView(.periodic(from: .now, by: 1)) { context in
      if let message = shown(at: context.date) {
        let stage = message.stage(at: context.date)
        Button { onOpen(message.id) } label: {
          HStack(spacing: Space.s) {
            Image(systemName: stage == .failed || stage == .unconfirmed ? "exclamationmark.triangle" : stage == .delivered ? "checkmark" : "arrow.up")
              .foregroundStyle(message.color(at: context.date))
            Text(message.agent).foregroundStyle(Nocturne.secondary)
            Text(message.title(at: context.date)).foregroundStyle(message.color(at: context.date)).lineLimit(1)
              .accessibilityIdentifier("sentStatus")
            Spacer()
            Image(systemName: "chevron.right").type(.caption).foregroundStyle(Nocturne.faint)
          }.type(.body).pill(.card, height: ControlSize.touch, inset: Space.l)
        }.buttonStyle(Pressable(wide: true)).accessibilityElement(children: .contain).accessibilityIdentifier("strip")
      } else if let key = c.lastLater {
        HStack(spacing: Space.s) {
          Image(systemName: "clock").foregroundStyle(Nocturne.later)
          Text(T("已放到稍后，会话没有收到回复", "Set aside. Nothing was sent.")).foregroundStyle(Nocturne.body)
          Spacer()
          Button { c.takeBack(key) } label: {
            Text(T("撤销", "Undo")).fontWeight(.semibold).foregroundStyle(Nocturne.pickTitle).frame(minWidth: ControlSize.touch, minHeight: ControlSize.touch)
          }.buttonStyle(Pressable())
        }
        .type(.body).pill(.card, height: ControlSize.touch, inset: Space.l)
        .task(id: key) {
          try? await Task.sleep(for: .seconds(5))
          if !Task.isCancelled, c.lastLater == key { c.lastLater = nil }
        }
      }
    }
    .phonePage()
  }
  private func shown(at now: Date) -> Sent? {
    c.sent.last {
      switch $0.stage(at: now) {
      case .failed, .unconfirmed: !$0.seen
      case .sending, .accepted: true
      case .delivered, .queued: now.timeIntervalSince($0.delivered ?? $0.time) < 5
      }
    }
  }
}

struct Login: View {
  let c: Client
  @Environment(\.openURL) private var openURL
  var body: some View {
    if let url = c.login {
      PillButton(title: T("登录 Tailscale · 可选 Google", "Sign in to Tailscale · Google works"), weight: .warm, wide: true) {
        openURL(url)
      }
    }
  }
}

struct Reconnect: View {
  let c: Client
  var body: some View {
    PillButton(
      title: c.reconnecting ? T("正在重新连接…", "Reconnecting…") : T("重新连接", "Reconnect"), icon: "arrow.clockwise", wide: true
    ) { Task { await c.reconnect() } }
    .disabled(c.reconnecting || c.busy).accessibilityIdentifier("reconnect")
  }
}

struct Devices: View {
  @Bindable var c: Client
  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: Space.l) {
        SectionCard(title: "Mac", caption: "Tailscale · \(c.statusLabel)") {
          Login(c: c)
          if c.peers.isEmpty {
            Text(T("还没有找到 Mac", "No Mac found yet")).type(.reading).foregroundStyle(Nocturne.secondary)
          }
          ForEach(c.peers) { peer in
            let offline = c.offline(peer.id)
            RowLine()
            HStack(spacing: Space.m) {
              Image(systemName: "desktopcomputer").type(.reading).foregroundStyle(Nocturne.secondary)
              RowText(title: peer.Name, detail: c.failures[peer.id])
              Spacer(minLength: Space.s)
              StatusDot(color: offline ? Nocturne.faint : Nocturne.settled)
              Text(offline ? T("离线", "Offline") : T("在线", "Online")).type(.body)
                .foregroundStyle(offline ? Nocturne.secondary : Nocturne.settled).fixedSize()
            }
          }
          Reconnect(c: c)
        }
        SectionCard(title: T("偏好设置", "Preferences")) { AdvanceToggle(c: c) }
        SectionCard(
          title: T("界面语言", "Language"),
          caption: T("只切换界面文字，会话原文保持不变。", "Only the interface changes. Conversations stay as written.")
        ) {
          Picker(
            T("界面语言", "Language"),
            selection: Binding(get: { PulseLanguage.isEnglish }, set: { PulseLanguage.isEnglish = $0 })
          ) {
            // Each language is named in its own words.
            Text(verbatim: "中文").tag(false)
            Text(verbatim: "English").tag(true)
          }.pickerStyle(.segmented)
        }
      }.phonePage().padding(.vertical, Space.l)
    }.refreshable { await c.refresh() }
  }
}

struct AdvanceToggle: View {
  @Bindable var c: Client
  var body: some View {
    Toggle(T("确认后自动翻页", "Turn the page after confirming"), isOn: $c.advances)
      .type(.reading).foregroundStyle(Nocturne.body).tint(Nocturne.warm)
  }
}
