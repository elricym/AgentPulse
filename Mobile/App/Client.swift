import SwiftUI
import UserNotifications

struct Peer: Decodable, Identifiable {
  var ID, Name: String
  var Online: Bool
  var id: String { self.ID }
}
/// What an option does. The text is exactly what the Mac would send.
struct Choice: Decodable, Identifiable {
  let Index: Int
  let Label, Kind, Text: String
  /// What follows from it, and why Pulse listed it.
  var Detail, Why: String?
  var Pick: Bool?
  var id: Int { Index }
  var isMessage: Bool { Kind == "reply" }
  var isRule: Bool { Kind == "update_policy" }
}
/// A message from this phone, kept with its text until the app closes.
struct Sent: Identifiable {
  enum Stage { case sending, accepted, delivered, queued, failed, unconfirmed }
  let id = UUID()
  let text, host, group, source, agent, project, question: String
  /// The entries already there when it was sent. A new card afterwards is its receipt.
  let known: Set<String>
  /// The time of a turn that already showed the same words, so it cannot count as the receipt.
  let earlier: Double
  let time = Date.now
  var accepted = false
  var delivered: Date?
  var queued = false
  var failed = false
  /// Nobody can tell whether it arrived.
  var lost = false
  var reason = ""
  /// The user has opened this receipt.
  var seen = false

  func stage(at now: Date = .now) -> Stage {
    if failed { return .failed }
    if lost { return .unconfirmed }
    if queued { return .queued }
    if delivered != nil { return .delivered }
    if now.timeIntervalSince(time) > 30 { return .unconfirmed }
    return accepted ? .accepted : .sending
  }
  /// Its question leaves the queue while the answer is on its way.
  var settles: Bool {
    switch stage() {
    case .failed, .unconfirmed: false
    case .sending, .accepted: true
    // The Mac decides in the end. A question it still lists comes back.
    case .delivered, .queued: Date.now.timeIntervalSince(delivered ?? time) < 20
    }
  }
}
/// One question the user asked Pulse about a card. Pulse has not answered while Answer is missing.
struct Exchange: Decodable, Equatable {
  let Question: String
  let Answer: String?
}
/// A question for Pulse until the Mac lists it with its card. No conversation hears about it.
struct Ask {
  enum Stage: Equatable { case sending, accepted, refused(String), unsure }
  let text: String
  /// The questions the card already showed.
  let known: [String]
  var stage = Stage.sending
  /// The Mac cuts long questions short in its list.
  func shows(in card: Post) -> Bool {
    let listed = (card.Answers ?? []).map(\.Question)
    return listed != known && listed.last?.prefix(999) == text.prefix(999)
  }
}
struct Draft: Codable {
  var text: String
  let group: String
}
struct Post: Decodable, Identifiable {
  let ID, Session, Title, Body, Agent, Project, State: String
  let Time: Double
  let Options: [String]?
  let Choices: [Choice]?
  let CanReply, CanStop, Failed: Bool?
  /// Set when a reply runs with the permissions of a session open on the Mac.
  let Access: String?
  /// An older Mac app leaves these out.
  let Question, Asked, Advice, Notice, Route: String?
  let Quoted: Bool?
  let Facts: CardFacts?
  /// Questions for Pulse about this card, oldest first.
  let Answers: [Exchange]?
  var host = ""
  enum CodingKeys: String, CodingKey {
    case ID, Session, Title, Body, Agent, Project, State, Time, Options, Choices, CanReply, CanStop,
      Failed, Access, Question, Asked, Advice, Notice, Route, Quoted, Facts, Answers
  }
  var id: String { host + ":" + self.ID }
  var group: String { host + ":" + Session }
  /// A card's ID ends with its update time. The rest stays the same while the card changes.
  var source: String {
    guard self.ID.hasPrefix("card:"), let end = self.ID.lastIndex(of: ":") else { return self.ID }
    return String(self.ID[..<end])
  }
  /// The same question across refreshes.
  var key: String { host + ":" + source }
  /// Where its draft is kept: one per question, or one per conversation when nothing is asked.
  var slot: String { pending ? key : group }
  var pending: Bool { State == "待拍板" }
  var native: Bool { self.ID.hasPrefix("native:") }
  var gate: Bool { self.ID.hasPrefix("gate:") }
  /// Only an open card can be asked about. The Mac has nothing to ask from in any other entry.
  var askable: Bool { pending && self.ID.hasPrefix("card:") }
  /// A card, a question being read or an earlier turn, and not the conversation itself.
  var aboutConversation: Bool { gate || self.ID.hasPrefix("card:") || self.ID.hasPrefix("history:") }
  var waitsOnMac: Bool { State == "等你在 Mac 上确认" }
  /// An older Mac app sends labels only.
  var choices: [Choice] {
    Choices ?? (Options ?? []).enumerated().map {
      Choice(Index: $0.offset, Label: $0.element, Kind: "", Text: $0.element)
    }
  }
  /// Opening the Mac window and ignoring the card are not answers.
  var answers: [Choice] {
    let shown = choices.filter { $0.Kind != "focus" }
    let picks = shown.filter { $0.Kind != "dismiss" }
    return picks.isEmpty ? shown : picks
  }
  var extras: [Choice] {
    let shown = Set(answers.map(\.id))
    return choices.filter { !shown.contains($0.id) }
  }
  var pick: Choice? { answers.first { $0.Pick == true } }
  var heading: String { Question.flatMap { $0.isEmpty ? nil : $0 } ?? Title }
  /// The agent's words, without the delivery news that older phones read at the top.
  var words: String {
    guard let Notice, Body.hasPrefix(Notice) else { return Body }
    return Body.dropFirst(Notice.count).trimmingCharacters(in: .whitespacesAndNewlines)
  }
  var failed: Bool { Failed == true || ["失败", "未发送", "出错了"].contains(State) }
  var working: Bool { ["正在发送", "已送达", "正在处理", "正在停止"].contains(State) }
  var canReply: Bool { !self.ID.hasPrefix("history:") && (!native || CanReply == true) }
  var canStop: Bool { native && CanStop == true }
}
struct Snapshot: Decodable {
  let Error: String
  let Projects: [String]?
  let Items: [Post]?
  let Native: Bool?
  let Selected: String?
  /// What was said in a recording. Empty when nothing was heard.
  let Text: String?
  /// An older Mac does not take questions, and would say that the card has changed.
  let CanAsk: Bool?
  /// The last line of the conversation with Pulse. An older Mac has no such conversation.
  let Pulse: PulseTalk?
}
/// The Mac answered and said no, so nothing was sent. Any other error leaves that open.
struct Refusal: LocalizedError {
  let reason: String
  var errorDescription: String? { reason }
}
struct Packet: Decodable {
  let State, Login, Error: String
  let Peers: [Peer]?
  let Data: Snapshot?
}
/// Carries calls to the Macs, side by side. Each one blocks its thread until the answer is there, so they
/// run on a queue of their own and never hold the few threads that all Swift tasks share.
final class Transport: Sendable {
  private let lines = DispatchQueue(label: "agentpulse.network", qos: .userInitiated, attributes: .concurrent)

  /// Ends refreshes and recordings on their way. Waits for a message being sent, which is never cut off.
  func reset() async {
    await withCheckedContinuation { done in
      lines.async {
        PulseReset()
        done.resume()
      }
    }
  }
  func call(_ peer: String = "", _ fields: [String: String] = [:]) async throws -> Packet {
    try await blocking { [self] in
      let body = String(decoding: try JSONEncoder().encode(fields), as: UTF8.self)
      let (folder, lab) = try state()
      return try read(PulseRequest(folder, lab, peer, body), from: peer)
    }
  }
  /// Has the Mac write down a recording. Empty when nothing was said.
  func voice(_ peer: String, _ file: URL) async throws -> String {
    try await blocking { [self] in
      let (folder, lab) = try state()
      guard let words = try read(PulseVoice(folder, lab, peer, file.path), from: peer).Data?.Text else {
        throw URLError(.cannotParseResponse)
      }
      return words
    }
  }
  private func blocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { answer in
      lines.async { answer.resume(with: Result(catching: work)) }
    }
  }
  private func state() throws -> (folder: String, lab: String) {
    var lab = ""
    #if DEBUG && targetEnvironment(simulator)
      lab = ProcessInfo.processInfo.environment["PULSE_LAB_URL"] ?? ""
    #endif
    var url = URL.applicationSupportDirectory.appending(
      path: lab.isEmpty ? "tailnet" : "lab-" + (URL(string: lab)?.port?.description ?? "temp"))
    try FileManager.default.createDirectory(
      at: url, withIntermediateDirectories: true,
      attributes: [.protectionKey: FileProtectionType.complete])
    var flags = URLResourceValues()
    flags.isExcludedFromBackup = true
    try url.setResourceValues(flags)
    return (url.path, lab)
  }
  private func read(_ answer: UnsafeMutablePointer<CChar>?, from peer: String) throws -> Packet {
    guard let ptr = answer else { throw URLError(.cannotConnectToHost) }
    defer { free(ptr) }
    let result = try JSONDecoder().decode(Packet.self, from: Data(bytes: ptr, count: strlen(ptr)))
    if !result.Error.isEmpty {
      throw NSError(domain: "Pulse", code: 1, userInfo: [NSLocalizedDescriptionKey: result.Error])
    }
    if let reason = result.Data?.Error, !reason.isEmpty { throw Refusal(reason: reason) }
    if !peer.isEmpty && result.Data == nil { throw URLError(.notConnectedToInternet) }
    return result
  }
}

@MainActor @Observable final class Client {
  let network = Transport()
  var peers = [Peer]()
  var feeds = [String: Snapshot]()
  /// Tailscale's own word for the connection, or what went wrong.
  var status = "Starting"
  var statusLabel: String {
    if reconnecting { return T("正在重新连接", "Reconnecting") }
    return switch status {
    case "Running": T("已连接", "Connected")
    case "NeedsLogin", "NeedsMachineAuth": T("需要登录", "Sign-in needed")
    case "Starting", "NoState": T("正在连接", "Connecting")
    case "Stopped": T("已断开", "Disconnected")
    default: status
    }
  }
  var error = ""
  var login: URL?
  var busy = false
  var selectedGroup: String?
  var refreshing = false
  var reconnecting = false
  /// Connecting takes longer than usual, so the way out is worth showing.
  var slow = false
  private var waitingSince: Date?
  private var patience = Client.firstWait
  /// Seconds without a connection before starting over. Doubles each time, up to the longest.
  private static let firstWait = 20.0
  private static let longestWait = 160.0
  var failures = [String: String]()
  /// Newest last.
  var sent = [Sent]()
  /// Set aside until a time, or for good with -1. The question stays open on the Mac.
  var notes = UserDefaults.standard.dictionary(forKey: "notes") as? [String: Double] ?? [:]
  /// The last question set aside, while it can be taken back with one tap.
  var lastLater: String?
  var drafts = Client.savedDrafts()
  /// Unfinished questions for Pulse, by card. Kept apart from drafts, so they never end up in a reply.
  private var questions = UserDefaults.standard.dictionary(forKey: "questions") as? [String: String] ?? [:]
  /// The latest question for Pulse about each card, while there is something to say about it.
  private(set) var asks = [String: Ask]()
  /// The question on screen, and the order they came in.
  var current: String?
  private var order = [String]()
  /// The question just answered, kept on screen when pages do not turn by themselves.
  var held: Post?
  var advances = UserDefaults.standard.object(forKey: "advance") as? Bool ?? true {
    didSet { UserDefaults.standard.set(advances, forKey: "advance") }
  }

  var all: [Post] {
    feeds.flatMap { key, value in
      (value.Items ?? []).map {
        var p = $0
        p.host = key
        return p
      }
    }.sorted { $0.Time > $1.Time }
  }
  var pending: [Post] { all.filter(\.pending) }
  var later: [Post] { pending.filter(isLater) }
  /// Open questions in a steady order. New ones join at the end, so the page under a thumb never changes.
  var queue: [Post] {
    var open = [String: Post]()
    for p in pending where !isLater(p) && !isSettling(p) { open[p.key] = p }
    if let held, open[held.key] == nil { open[held.key] = held }
    return order.compactMap { open[$0] }
  }
  var feed: [Post] {
    var keys = Set<String>()
    let posts = all.filter { !$0.ID.hasPrefix("history:") }
    // A resolved Master receipt must not hide the live native reply or stop control.
    let candidates = posts.filter(\.pending) + posts.filter(\.native) + posts
    return candidates.filter { keys.insert($0.group).inserted }.sorted {
      $0.Time > $1.Time
    }
  }
  /// One entry per conversation, as the agent itself reports it. Cards about it are left out.
  var conversations: [Post] {
    var seen = Set<String>()
    return all.filter { !$0.aboutConversation && seen.insert($0.group).inserted }
  }
  /// The one that started last comes first, so rows do not trade places while they work.
  var running: [Post] {
    conversations.filter(\.working).sorted { (started[$0.group] ?? $0.Time, $0.group) > (started[$1.group] ?? $1.Time, $1.group) }
  }
  private var started = [String: Double]()

  struct Inbox {
    var waiting = [Post](), running = [Post](), past = [Post]()
    var all: [Post] { waiting + running + past }
  }
  /// Open questions, then what is running, then the latest card of every other conversation.
  var inbox: Inbox {
    let asked = pending.filter { !isSettling($0) }
    var taken = Set(asked.map(\.group))
    let stuck = conversations.filter { $0.waitsOnMac && taken.insert($0.group).inserted }
    let running = running.filter { taken.insert($0.group).inserted }
    let past = all.filter { $0.ID.hasPrefix("card:") && !$0.pending && taken.insert($0.group).inserted }
    return Inbox(waiting: (asked + stuck).sorted { $0.Time > $1.Time }, running: running, past: past)
  }
  func isLater(_ p: Post) -> Bool {
    guard let until = notes[p.key] else { return false }
    return until < 0 || until > Date.now.timeIntervalSince1970
  }
  func isSettling(_ p: Post) -> Bool {
    sent.contains { $0.host == p.host && $0.source == p.source && $0.settles }
  }
  func message(for p: Post) -> Sent? {
    sent.last { p.pending ? $0.host == p.host && $0.source == p.source : $0.group == p.group }
  }
  func offline(_ host: String) -> Bool {
    reconnecting || status != "Running" || feeds[host] == nil || failures[host] != nil
  }
  func device(_ host: String) -> String { peers.first { $0.id == host }?.Name ?? "Mac" }

  func refresh() async {
    guard !refreshing else { return }
    refreshing = true
    defer { refreshing = false }
    await sync()
    await recover()
  }
  /// Time spent in the background is not time spent waiting.
  func resume() { waitingSince = nil }

  /// Tailscale can wait forever on a connection that will never answer. Starting over gets a new one.
  private func recover() async {
    // Signing in and approval wait for a person.
    let waiting = status != "Running" && status != "NeedsMachineAuth" && !(status == "NeedsLogin" && login != nil)
    guard waiting else {
      waitingSince = nil
      patience = Self.firstWait
      slow = false
      return
    }
    let since = waitingSince ?? .now
    waitingSince = since
    let waited = Date.now.timeIntervalSince(since)
    if waited > 6 { slow = true }
    guard waited >= patience, !busy else { return }
    patience = min(patience * 2, Self.longestWait)
    await reconnect()
  }

  /// Drops the connection and builds a new one. The login, drafts and questions stay.
  func reconnect() async {
    guard !reconnecting, !busy else { return }
    reconnecting = true
    await network.reset()
    restarted = calls
    status = "Starting"
    login = nil
    failures = [:]
    waitingSince = .now
    reconnecting = false
    // A refresh that was cut off may still be on its way out, or be the one that got here.
    if refreshing { await sync() } else { await refresh() }
  }

  // Calls overlap, so an answer can arrive after a newer one. Each call takes a number when it starts, and its
  // answer counts only while nothing newer is known about the same Mac. "" stands for the account itself.
  private var calls = 0
  private var known = [String: Int]()
  /// Calls up to this one used a connection that has been dropped.
  private var restarted = 0
  /// Macs that took a message after the list on screen was made. That list says nothing about the message.
  private var outdated = Set<String>()
  private func number() -> Int {
    calls += 1
    return calls
  }
  private func isNews(_ call: Int, about host: String = "") -> Bool {
    guard call > restarted, call > known[host, default: 0] else { return false }
    known[host] = call
    return true
  }

  private func sync() async {
    let call = number()
    do {
      let p = try await network.call()
      guard isNews(call) else { return }
      status = p.State
      login = p.Login.hasPrefix("https://") ? URL(string: p.Login) : nil
      peers = (p.Peers ?? []).sorted { $0.ID < $1.ID }
      guard status == "Running" else { return }
      feeds = feeds.filter { key, _ in peers.contains { $0.ID == key } }
      // A Mac that left the account takes its questions with it.
      settle()
      await withTaskGroup(of: Void.self) { group in
        for peer in peers { group.addTask { await self.pull(peer.ID) } }
      }
    } catch { if isNews(call) { status = error.localizedDescription } }
  }

  /// Asks one Mac for its list and shows it at once, without waiting for the others.
  private func pull(_ host: String) async {
    let call = number()
    do {
      let news = try await network.call(host, ["Action": "feed"]).Data
      guard isNews(call, about: host) else { return }
      feeds[host] = news
      outdated.remove(host)
      if let index = peers.firstIndex(where: { $0.ID == host }) { peers[index].Online = true }
      failures[host] = nil
    } catch {
      guard isNews(call, about: host) else { return }
      failures[host] = error.localizedDescription
    }
    settle()
  }

  private func settle() {
    started = Dictionary(uniqueKeysWithValues: conversations.filter(\.working).map { ($0.group, started[$0.group] ?? $0.Time) })
    settleSent()
    settleAsks()
    settleQueue()
  }

  /// Follows the open questions. A question Pulse was still reading hands its place and draft to the card.
  private func settleQueue() {
    let open = pending
    let keys = Set(open.map(\.key))
    for old in order where !keys.contains(old) && old.contains(":gate:") {
      guard let group = drafts[old]?.group ?? groups[old],
        let card = open.first(where: { $0.group == group && !$0.gate && !order.contains($0.key) }),
        let index = order.firstIndex(of: old)
      else { continue }
      order[index] = card.key
      renamed[old] = card.key
      identities[card.key] = identities[old] ?? old
      if let draft = drafts.removeValue(forKey: old) { drafts[card.key] = draft }
      if let until = notes[old] {
        notes[card.key] = until
        notes[old] = nil
      }
      if current == old { current = card.key }
    }
    order.removeAll { !keys.contains($0) && $0 != held?.key }
    order += open.map(\.key).filter { !order.contains($0) }
    groups = Dictionary(open.map { ($0.key, $0.group) }, uniquingKeysWith: { first, _ in first })
    // A Mac that did not answer still has its questions. Only forget what a live one no longer lists.
    let live = Set(peers.map(\.id).filter { !offline($0) })
    let known = keys.union(all.map(\.group))
    let gone = { (key: String) in !known.contains(key) && live.contains { key.hasPrefix($0 + ":") } }
    for key in notes.keys where gone(key) || !key.contains(":") {
      UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [key])
      notes[key] = nil
    }
    for (key, draft) in drafts where gone(key) {
      drafts[key] = nil
      // Answered somewhere else. Words not sent yet move to the conversation's own reply field.
      if known.contains(draft.group), drafts[draft.group] == nil { drafts[draft.group] = draft }
    }
    // A question for Pulse makes no sense without its card, and must not turn into a message.
    for key in Set(questions.keys).union(asks.keys) where gone(key) {
      questions[key] = nil
      asks[key] = nil
    }
    UserDefaults.standard.set(notes, forKey: "notes")
    saveDrafts()
  }
  private var groups = [String: String]()
  /// A card that took over from a question Pulse was reading, by the old key and by the new one.
  private var renamed = [String: String]()
  private var identities = [String: String]()
  /// Stays the same through that change, so typing is not interrupted.
  func identity(_ p: Post) -> String { identities[p.key] ?? p.key }
  private func slot(_ p: Post) -> String { renamed[p.slot] ?? p.slot }

  // MARK: Drafts

  func draft(_ p: Post) -> String { drafts[slot(p)]?.text ?? "" }
  func write(_ text: String, for p: Post) {
    drafts[slot(p)] = text.isEmpty ? nil : Draft(text: text, group: p.group)
    saveDrafts()
  }
  /// Adds to what is already typed and never replaces it.
  func add(_ text: String, for p: Post) {
    let typed = draft(p)
    write(typed.isEmpty || typed == text ? text : typed + "\n" + text, for: p)
  }
  /// Continues what is already typed with what was said.
  func dictate(_ words: String, for p: Post, toPulse: Bool) {
    if toPulse {
      writeQuestion(VoiceTranscript.append(words, to: question(p)), about: p)
    } else {
      write(VoiceTranscript.append(words, to: draft(p)), for: p)
    }
  }
  func question(_ p: Post) -> String { questions[p.key] ?? "" }
  func writeQuestion(_ text: String, about p: Post) {
    questions[p.key] = text.isEmpty ? nil : text
    // Without its text there is nothing left to try again.
    if text.isEmpty, let stage = asks[p.key]?.stage, stage != .sending, stage != .accepted { asks[p.key] = nil }
    saveDrafts()
  }
  private func saveDrafts() {
    UserDefaults.standard.set(try? JSONEncoder().encode(drafts), forKey: "drafts")
    UserDefaults.standard.set(questions, forKey: "questions")
  }
  private static func savedDrafts() -> [String: Draft] {
    UserDefaults.standard.data(forKey: "drafts").flatMap {
      try? JSONDecoder().decode([String: Draft].self, from: $0)
    } ?? [:]
  }

  // MARK: Sending

  /// Sends a message into a conversation and follows it until the conversation has it.
  @discardableResult
  func say(_ text: String, to post: Post, option: Choice? = nil) async -> Bool {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !busy, !text.isEmpty, !offline(post.host) else { return false }
    let posts = all.filter { $0.group == post.group }
    let message = Sent(
      text: text, host: post.host, group: post.group, source: post.source, agent: post.Agent,
      project: post.Project, question: post.heading, known: Set(posts.map(\.source)),
      earlier: posts.first { $0.native && Self.shows(text, $0) }?.Time ?? 0)
    if !advances, post.pending { held = post }
    sent.append(message)
    if sent.count > 40 { sent.removeFirst() }
    // An unchanged suggestion keeps its option, so the Mac still knows which one was chosen.
    let fields =
      if let option, option.Text.trimmingCharacters(in: .whitespacesAndNewlines) == text {
        ["Action": "option", "ID": post.ID, "Option": String(option.Index)]
      } else { ["Action": "reply", "ID": post.ID, "Text": text] }
    do {
      try await request(post.host, fields) { [self] in
        change(message.id) {
          $0.accepted = true
          // The Mac answers for a plain session only after its window has taken the text.
          if post.ID.hasPrefix("session:") { $0.delivered = .now }
        }
        if draft(post).trimmingCharacters(in: .whitespacesAndNewlines) == text { write("", for: post) }
      }
      settleSent()
      if selectedGroup == nil { selectedGroup = post.group }
      return true
    } catch {
      change(message.id) {
        $0.reason = error.localizedDescription
        if error is Refusal { $0.failed = true } else { $0.lost = true }
      }
      if held?.key == post.key { held = nil }
      if draft(post).isEmpty { write(text, for: post) }
      return false
    }
  }
  private func change(_ id: UUID, _ edit: (inout Sent) -> Void) {
    if let index = sent.firstIndex(where: { $0.id == id }) { edit(&sent[index]) }
  }
  func open(_ message: Sent) { change(message.id) { $0.seen = true } }

  private static func shows(_ text: String, _ turn: Post) -> Bool {
    turn.Title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200) == text.prefix(200)
  }

  /// Reads the result from the card or conversation that carries it. The feed may be showing a newer entry.
  private func settleSent() {
    for message in sent where message.accepted && !message.failed && !outdated.contains(message.host) && Date.now.timeIntervalSince(message.time) < 600 {
      let posts = all.filter { $0.group == message.group && !$0.ID.hasPrefix("history:") }
      let turn = posts.first { $0.native && Self.shows(message.text, $0) && $0.Time > message.earlier }
      let receipts = posts.filter {
        $0.ID.hasPrefix("card:") && ($0.source == message.source || !message.known.contains($0.source))
      }
      change(message.id) {
        if let turn {
          // A turn that failed may or may not have taken the message in.
          switch turn.State {
          case "未发送": $0.failed = true
          case "失败", "出错了", "结果未确认": if $0.delivered == nil { $0.lost = true }
          default:
            $0.delivered = $0.delivered ?? .now
            $0.queued = false
            $0.lost = false
          }
        } else if let bad = receipts.first(where: \.failed), $0.delivered == nil {
          $0.failed = true
          $0.reason = bad.Notice ?? ""
        } else if let receipt = receipts.first(where: { ["已发送", "已排队", "结果未确认"].contains($0.State) }) {
          if receipt.State == "结果未确认" {
            if $0.delivered == nil { $0.lost = true }
          } else {
            $0.delivered = $0.delivered ?? .now
            $0.queued = receipt.State == "已排队"
            $0.lost = false
          }
        }
      }
      if let now = sent.first(where: { $0.id == message.id }), now.failed,
        let p = pending.first(where: { $0.host == now.host && $0.source == now.source }), draft(p).isEmpty
      {
        if held?.key == p.key { held = nil }
        write(now.text, for: p)
      }
    }
  }

  /// A list asked for before the Mac answered may still show the old state, even an earlier failure of the
  /// same question, so it no longer counts.
  private func deliver(_ host: String, _ command: [String: String]) async throws -> Packet {
    defer {
      known[host] = calls
      outdated.insert(host)
    }
    return try await network.call(host, command)
  }

  /// Runs `accepted` before the refresh, so the refreshed feed already knows about it.
  private func request(_ host: String, _ fields: [String: String], accepted: () -> Void = {}) async throws {
    guard !busy else { throw Refusal(reason: T("上一条还在发送", "Still sending the last one")) }
    busy = true
    defer { busy = false }
    var command = fields
    command["Nonce"] = UUID().uuidString
    let response = try await deliver(host, command)
    if let selected = response.Data?.Selected, !selected.isEmpty { selectedGroup = host + ":" + selected }
    accepted()
    // The regular refresh may be waiting for another Mac.
    await pull(host)
  }
  func send(_ host: String, _ fields: [String: String]) async -> Bool {
    do {
      try await request(host, fields)
      return true
    } catch {
      self.error = error.localizedDescription
      return false
    }
  }

  // MARK: Asking Pulse

  func canAsk(_ p: Post) -> Bool { p.askable && feeds[p.host]?.CanAsk == true }

  /// Asks Pulse about an open card. The card stays open and no conversation hears about it, so there is no
  /// receipt. The Mac only says whether it took the question. Pulse's answer comes with the card.
  func ask(_ text: String, about post: Post) async {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !busy, !text.isEmpty, !offline(post.host), canAsk(post) else { return }
    let key = post.key
    asks[key] = Ask(text: text, known: (post.Answers ?? []).map(\.Question))
    do {
      try await request(post.host, ["Action": "askPulse", "ID": post.ID, "Text": text]) { [self] in
        asks[key]?.stage = .accepted
        forget(text, about: post)
      }
    } catch { asks[key]?.stage = (error as? Refusal).map { .refused($0.reason) } ?? .unsure }
  }
  /// The question arrived. Whatever was typed since then stays.
  private func forget(_ text: String, about p: Post) {
    if question(p).trimmingCharacters(in: .whitespacesAndNewlines) == text { writeQuestion("", about: p) }
  }
  private func settleAsks() {
    for (key, ask) in asks {
      guard let card = all.first(where: { $0.key == key }) else { continue }
      // The Mac lists a question before it says yes, so any newer list has it.
      if ask.stage == .accepted, !outdated.contains(card.host) { asks[key] = nil }
      // Nobody knew whether this one arrived. Now it is there.
      if ask.stage == .unsure, ask.shows(in: card) {
        asks[key] = nil
        forget(ask.text, about: card)
      }
    }
  }

  // MARK: Later

  /// Puts a question aside. The conversation hears nothing and the question stays open.
  func setAside(_ p: Post, remind: Bool) async {
    notes[p.key] = remind ? Date.now.timeIntervalSince1970 + 900 : -1
    lastLater = p.key
    UserDefaults.standard.set(notes, forKey: "notes")
    let center = UNUserNotificationCenter.current()
    center.removePendingNotificationRequests(withIdentifiers: [p.key])
    guard remind else { return }
    let content = UNMutableNotificationContent()
    content.title = "Agent Pulse"
    content.body = T("请检查待拍板事项", "A question is waiting for you")
    content.sound = .default
    do {
      guard try await center.requestAuthorization(options: [.alert, .sound]) else {
        throw URLError(.noPermissionsToReadFile)
      }
      // It may have been taken back while the permission dialog was up.
      guard notes[p.key] != nil else { return }
      try await center.add(
        .init(
          identifier: p.key, content: content,
          trigger: UNTimeIntervalNotificationTrigger(timeInterval: 900, repeats: false)))
    } catch {
      self.error = T("已放到稍后，但没有通知权限，到时不会提醒。15 分钟后会回到「决策」。",
        "Set aside, but notifications are off. It returns to Decisions in 15 minutes.")
    }
  }
  func takeBack(_ key: String) {
    notes[key] = nil
    if lastLater == key { lastLater = nil }
    UserDefaults.standard.set(notes, forKey: "notes")
    UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [key])
    current = key
  }
}
