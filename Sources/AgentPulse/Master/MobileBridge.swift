import Combine
import CryptoKit
import Foundation

/// Answers phone requests that the receiver has already checked for the account owner.
/// The receiver owns the tailnet and never sees the Master socket.
@MainActor final class MobileBridge {
    struct Request: Decodable {
        let Action, ID, Text, Option: String
        /// A recording to turn into text.
        var Audio: Data?
    }
    /// What tapping an option would do, so the phone can show it before anything is sent.
    struct Choice: Encodable, Equatable {
        let Index: Int
        let Label, Kind, Text: String
        /// What follows from it, in one line.
        var Detail: String?
        /// Why Master listed it.
        var Why: String?
        /// The one Master recommends.
        var Pick: Bool?
    }
    /// One question the user asked Pulse about a card. Nothing here was sent to a conversation.
    struct Answer: Encodable, Equatable {
        let Question: String
        /// Left out until Pulse has answered.
        var Answer: String?
    }
    struct Entry: Encodable {
        let ID, Session, Title, Body, Agent, Project, State: String
        let Time: Double
        var Options: [String] = []
        var Choices: [Choice]?
        /// The last message for this card did not reach its conversation.
        var Failed: Bool?
        var CanReply: Bool?
        var CanStop: Bool?
        /// Set when a reply runs with the original session's permissions.
        var Access: String?
        // Older phones ignore what follows and keep reading Title and Body.
        /// The question itself. Title stays the conversation's name, or the last message for a native one.
        var Question: String?
        /// What the user asked for.
        var Asked: String?
        var Advice: String?
        var Facts: CardFacts?
        /// Delivery news that older phones find at the top of Body.
        var Notice: String?
        /// Body holds the agent's own words. False when only Master's description is known.
        var Quoted: Bool?
        /// How a reply reaches the conversation: background, visibleChat or silentHook.
        var Route: String?
        /// The latest questions asked about this card, oldest first. Left out when there are none.
        var Answers: [Answer]?
    }
    struct Response: Encodable {
        var Error = ""
        var Items: [Entry] = []
        var Native = true
        var Selected: String?
        /// Shared folders, most recently used first. The receiver orders its project list by this.
        var Recent: [String]?
        /// What was said in a recording. Empty when nothing was heard.
        var Text: String?
        /// This Mac takes questions about a card. An older one answers them as if the card had changed.
        var CanAsk: Bool?
        /// The conversation with Pulse. An older Mac says nothing about it.
        var Pulse: Talk?
    }
    let link: MobileLink
    private let store: StateStore
    private let engine: WorkstreamEngine
    private let reader = TranscriptTailReader()
    private var updates = Set<AnyCancellable>()
    private var projects: [String] { link.projects }

    init(store: StateStore, engine: WorkstreamEngine, link: MobileLink) {
        self.store = store
        self.engine = engine
        self.link = link
        link.respond = { [weak self] request in
            guard let self else { return Response(Error: T("Agent Pulse 正在退出", "Agent Pulse is quitting")) }
            let response = await self.handle(request)
            self.trace(request, response)
            return response
        }
        link.$projects.removeDuplicates().sink { NativeSessions.shared.share(Set($0)) }.store(in: &updates)
        let env = ProcessInfo.processInfo.environment
        if env["PULSE_RECEIVER"] != nil, let project = env["PULSE_PROJECT"] {
            // The launcher names exactly one project. Do not widen it.
            link.offer([nativePath(project)])
        } else {
            store.$sessions.combineLatest(engine.$workstreams)
                .debounce(for: .seconds(1), scheduler: DispatchQueue.main)
                .sink { [weak link] sessions, workstreams in
                    let paths = Set(sessions.compactMap(\.cwd) + workstreams.compactMap(\.repoPath)).map(nativePath)
                    link?.offer(paths.filter { MobileLink.isShareable($0) && FileManager.default.fileExists(atPath: $0) })
                }.store(in: &updates)
        }
        link.resumeIfEnabled()
    }

    func stop() { link.shutdown() }

    // MARK: Trace

    /// What each session last looked like to the phone, so the log shows changes and not every poll.
    private var served: [String: String]?

    /// Follows a message from the phone to its answer without writing any conversation text to the log.
    private func trace(_ request: Request, _ response: Response) {
        // Looked at every few seconds while it is open.
        if request.Action == "pulse" { return }
        guard request.Action == "feed" else {
            let result = response.Error.isEmpty ? "accepted" : "rejected: " + response.Error
            AppLogger.shared.info("request \(request.Action) \(Self.reference(request.ID)) text=\(Self.fingerprint(request.Text)) -> \(result)"
                + (response.Selected.map { " session=" + Self.reference($0) } ?? ""), category: "phone")
            return
        }
        // Entries are ordered newest first within a session.
        var now = [String: String]()
        for entry in response.Items where !entry.ID.hasPrefix("history:") {
            let key = Self.reference(entry.ID) + " session=" + Self.reference(entry.Session)
            if now[key] == nil {
                now[key] = "state=\(Self.stateName(entry.State)) body=\(Self.fingerprint(entry.Body))"
                    + (entry.Answers.map { " answers=\($0.filter { $0.Answer != nil }.count)/\($0.count)" } ?? "")
            }
        }
        if let served {
            for (key, value) in now where served[key] != value {
                AppLogger.shared.info("shown \(key) \(value)", category: "phone")
            }
        }
        served = now
    }

    /// Keeps the kind and the end of the identifier. A new task carries a folder, which is reduced to its name.
    nonisolated static func reference(_ id: String) -> String {
        if id.isEmpty { return "-" }
        if id.hasPrefix("/") { return "project:" + URL(fileURLWithPath: id).lastPathComponent }
        let parts = id.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count > 1 else { return String(id.suffix(8)) }
        return parts[0] + ":" + parts[1].suffix(8)
    }

    nonisolated static func fingerprint(_ text: String) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data(text.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        return "\(text.count)/\(digest)"
    }

    /// A handled card's label can quote the start of the reply.
    nonisolated static func stateName(_ state: String) -> String {
        String(state.components(separatedBy: " · ")[0].prefix { $0 != "：" })
    }

    /// A new task carries its folder in ID, already resolved from the project label by the receiver.
    /// Other native actions find the folder through the session itself.
    nonisolated static func root(for request: Request, sessions: [NativeSession], projects: [String]) -> String? {
        let root = request.Action == "nativeNew" ? request.ID : sessions.first { $0.mobileID == request.ID }?.cwd
        return root.flatMap { projects.contains($0) ? $0 : nil }
    }
    /// The reply goes to the session, so the folder it belongs to counts, not where its agent happened to be.
    nonisolated static func project(of session: String?, at folder: String?, in sessions: [NativeSession]) -> String? {
        sessions.first { $0.hostID != nil && $0.hostID == session }?.cwd ?? folder.map(nativePath)
    }
    nonisolated static func recent(_ used: [(path: String, date: Date)], among projects: [String]) -> [String] {
        let shared = Set(projects)
        let latest = Dictionary(used.filter { shared.contains($0.path) }.map { ($0.path, $0.date) }, uniquingKeysWith: max)
        return latest.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key)
    }
    private static func choices(for card: MasterDecisionCard, engine: WorkstreamEngine) -> [Choice] {
        card.options.enumerated().compactMap { index, option in
            // A new task for another session is never dispatched in this mode.
            if option.kind == .dispatch, engine.replyDeliveryMode == .background { return nil }
            let text = option.kind == .reply ? option.instruction(fallback: option.label)
                : option.supportingText(fallback: card.detail ?? card.headline)
            return Choice(Index: index, Label: option.label, Kind: option.kind.rawValue, Text: text,
                          Detail: option.supportingText(fallback: card.detail ?? card.headline), Why: option.basis, Pick: option.isRecommended)
        }
    }

    /// The engine explains a refusal on the Mac only. A card that is still open and not being sent was refused.
    private func outcome(of card: MasterDecisionCard) -> Response {
        guard let now = engine.feedItems.first(where: { $0.id == card.id }), now.state == .pending,
              !engine.pendingDeliveries.contains(card.id) else { return Response() }
        return Response(Error: engine.deliveryErrors[card.id] ?? engine.lastBrainNote ?? T("没有执行，请在 Mac 上处理。", "Nothing was done. Handle it on the Mac."))
    }

    /// A Claude client that is still open keeps its own copy of the conversation, so a second process
    /// cannot continue it. Type into that window instead, the way card replies do.
    private func replyInOpenWindow(_ req: Request) async -> Response? {
        let native = NativeSessions.shared
        guard let session = native.sessions.first(where: { $0.mobileID == req.ID }), session.provider == "claude",
              let id = session.nativeID, projects.contains(session.cwd), session.canReply, !session.busy, !native.blocked(session),
              NativeRunner.hasClaudeWriter(id, root: NativeRunner.claudeSessionsRoot) else { return nil }
        guard req.Text.utf8.count <= 16_000 else { return Response(Error: T("指令过长", "The message is too long")) }
        if let reason = engine.refusal(for: req.Text) { return Response(Error: reason) }
        let live = store.sessions.first { $0.id == session.hostID }
        let outcome = await store.deliverVisibleReply(req.Text, session: live, agent: .claude, sessionID: session.hostID,
            projectName: live?.projectName ?? URL(fileURLWithPath: session.cwd).lastPathComponent, cwd: session.cwd,
            transcriptPath: session.file?.path, hostApp: live?.hostApp, hadLiveGate: false)
        guard outcome.didDeliverAsBubble else { return Response(Error: T("没有送到会话。文字已复制到 Mac 的剪贴板。", "Not delivered. The text is on the Mac’s clipboard.")) }
        return Response(Selected: "session:" + session.id)
    }

    // MARK: States shown on the phone

    /// The Mac's wording follows its own mechanics. The phone only needs to know where a message stands.
    nonisolated static func phoneState(_ state: String) -> String {
        switch state {
        case "正在连接", "已接受": return "正在发送"
        case "执行中": return NativeSession.working
        case "已完成": return "已回复"
        case "本地会话", "加载中": return "同步中"
        case "结果未知": return "结果未确认"
        default: return state
        }
    }

    nonisolated static func sessionState(_ status: AgentStatus) -> String {
        switch status {
        case .thinking, .tool: return NativeSession.working
        case .waiting: return NativeSession.needsMac
        case .done: return "已回复"
        case .idle: return "空闲"
        case .error: return "出错了"
        }
    }

    nonisolated static func cardState(_ label: String?) -> String {
        guard let label else { return "已处理" }
        // Copied to the Mac's clipboard means the conversation never got it.
        if label.hasPrefix("已复制") { return NativeSession.unsent }
        switch stateName(label) {
        case "已回复", "已送达原会话", "T3 已收到", "切窗发送": return "已发送"
        case "T3 已排队": return "已排队"
        case "已忽略", WorkstreamEngine.Closing.ignored.rawValue, WorkstreamEngine.Closing.opened.rawValue: return "已处理"
        case let head: return head
        }
    }

    static func cardID(_ c: MasterDecisionCard) -> String { "card:\(c.id):\(c.updatedAt.timeIntervalSince1970)" }
    private func sessionID(_ s: AgentSession) -> String { "session:\(s.id):\(s.updatedAt.timeIntervalSince1970)" }
    /// Only turns speech into text. The phone puts it in a reply field, and nothing is sent to a conversation.
    static func transcribe(_ request: Request, with voice: VoiceInputController) async -> Response {
        guard let clip = request.Audio else { return Response(Error: PhoneVoiceError.unreadable.localizedDescription) }
        do { return Response(Text: try await voice.transcribe(phoneClip: clip)) } catch {
            AppLogger.shared.warn("Phone voice failed: \(error.localizedDescription)", category: "voice")
            return Response(Error: error.localizedDescription)
        }
    }

    /// What the phone shows for one card.
    static func entry(for c: MasterDecisionCard, session: String, engine: WorkstreamEngine) -> Entry {
        let state: String
        switch c.state {
        case .pending: state = "待拍板"
        case .expired: state = "已过时"
        case .resolved: state = cardState(c.chosenOptionLabel)
        case .autoHandled: state = "已自动处理"
        }
        let quoted = PeekReadingDocument.inlineExcerpt(from: engine.resolvedSourceExcerpt(for: c))
        let original = quoted ?? c.detail ?? c.headline
        let busy = engine.pendingDeliveries.contains(c.id)
        let failed = !busy && (engine.deliveryErrors[c.id] != nil || state == NativeSession.unsent)
        let hint = busy ? T("正在发送，稍后会显示结果。", "Sending. The result will show here.") : (engine.deliveryErrors[c.id] ?? (state == NativeSession.unsent ? T("没有送到会话。文字已复制到 Mac 的剪贴板。", "Not delivered. The text is on the Mac’s clipboard.") : ""))
        let text = hint.isEmpty ? original : hint + "\n\n" + original
        return Entry(ID: cardID(c), Session: session, Title: engine.sessionName(for: c), Body: String(text.prefix(12000)), Agent: c.agent?.displayName ?? "Master", Project: c.projectName, State: state, Time: c.createdAt.timeIntervalSince1970, Options: c.state == .pending && !busy ? c.options.map(\.displayAction) : [],
                     Choices: c.state == .pending && !busy ? choices(for: c, engine: engine) : nil, Failed: failed ? true : nil,
                     Question: c.headline, Asked: c.userPrompt, Advice: c.advice, Facts: c.facts, Notice: hint.isEmpty ? nil : hint, Quoted: quoted != nil, Route: "\(engine.replyDeliveryMode)", Answers: answers(engine.cardAnswers[c.id] ?? []))
    }

    // MARK: Asking Pulse

    /// The phone polls the whole feed, so a card carries only its latest questions, each cut to a readable length.
    nonisolated static let answersShown = 5, questionShown = 1_000, answerShown = 4_000

    nonisolated static func answers(_ asked: [CardAnswer]) -> [Answer]? {
        func cut(_ text: String, to limit: Int) -> String { text.count > limit ? text.prefix(limit - 1) + "…" : text }
        let shown = asked.suffix(answersShown).map {
            Answer(Question: cut($0.question, to: questionShown), Answer: $0.answer.map { cut($0, to: answerShown) })
        }
        return shown.isEmpty ? nil : shown
    }

    /// Takes a question about an open decision and returns at once. Pulse's answer comes with the card in a later feed.
    /// The engine refuses every command but reading while Pulse answers, so asking never decides anything.
    static func ask(_ req: Request, engine: WorkstreamEngine) -> Response {
        guard !req.Text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return Response(Error: T("请先写下问题", "Write a question first")) }
        guard req.Text.utf8.count <= 16_000 else { return Response(Error: T("问题过长", "The question is too long")) }
        guard req.ID.hasPrefix("card:") else { return Response(Error: T("只能就待拍板的卡片追问 Pulse", "You can only ask Pulse about an open decision")) }
        guard let card = cards(engine).first(where: { cardID($0) == req.ID && $0.state == .pending }) else {
            return Response(Error: T("事项已变化，请刷新", "The question changed. Refresh."))
        }
        guard !engine.pendingDeliveries.contains(card.id) else { return Response(Error: T("这张卡正在发送回复，不能再追问", "A reply to this card is being sent, so it can no longer be asked about")) }
        guard engine.askAbout(card, question: req.Text) else {
            return Response(Error: T("Pulse 正在回答其他问题，请稍后再问", "Pulse is answering another question. Try again in a moment."))
        }
        return Response()
    }

    static func cards(_ engine: WorkstreamEngine) -> [MasterDecisionCard] {
        engine.feedItems.filter { $0.mergeKey != nil && !engine.isFromArchivedSession($0) }
    }

    private func handle(_ req: Request) async -> Response {
        if req.Action == "voice" { return await Self.transcribe(req, with: .shared) }
        if req.Action == "askPulse" { return Self.ask(req, engine: engine) }
        if let talk = Self.pulse(req, engine: engine) { return talk }
        let native = NativeSessions.shared
        if req.Action == "nativeNew" || req.ID.hasPrefix("native:") {
            if req.Action == "reply", let open = await replyInOpenWindow(req) { return open }
            guard let root = Self.root(for: req, sessions: native.sessions, projects: projects) else {
                return Response(Error: T("会话或项目已变化，请刷新后重试", "The session or project changed. Refresh and try again."))
            }
            return native.handleMobile(req, root: root)
        }
        if req.Action == "feed" { await native.reload() }
        let shared = native.sessions.filter { projects.contains($0.cwd) && ($0.busy || !$0.messages.isEmpty || $0.error != nil) }
        let groups = Dictionary(shared.compactMap { row in
            row.hostID.map { ("session:" + $0, "session:" + row.id) }
        }, uniquingKeysWith: { first, _ in first })
        let cards = Self.cards(engine)
        let live = engine.attentionItems.filter { $0.isAwaitingMaster && !$0.isTentative && !engine.isArchivedSession(sessionID: $0.primarySessionID, agent: $0.agent) }
        let nativeQuestions = engine.attentionItems.filter { $0.isNativeQuestion && !engine.isArchivedSession(sessionID: $0.primarySessionID, agent: $0.agent) }
        let sessions = store.sessions.filter { groups["session:" + $0.id] == nil && !engine.isArchivedSession(sessionID: $0.id, agent: $0.agent) }
        if req.Action == "feed" {
            let route = "\(engine.replyDeliveryMode)"
            var entries = live.map { a in
                Entry(ID: "gate:" + a.id, Session: groups["session:" + (a.primarySessionID ?? a.id)] ?? "session:" + (a.primarySessionID ?? a.id), Title: engine.sessionName(for: a), Body: a.evidence ?? a.reason, Agent: a.agent?.displayName ?? "Master", Project: a.projectName, State: "待拍板", Time: a.createdAt.timeIntervalSince1970,
                      Question: a.title, Quoted: a.evidence != nil, Route: route)
            }
            for a in nativeQuestions {
                let choices = a.options.enumerated().map { idx, opt in
                    Choice(Index: idx, Label: opt.label, Kind: opt.kind.rawValue,
                           Text: opt.instruction(fallback: opt.label), Detail: opt.supportingText(fallback: a.title),
                           Why: nil, Pick: opt.isRecommended)
                }
                let body = PeekReadingDocument.inlineExcerpt(from: a.evidence) ?? a.reason
                entries.append(Entry(
                    ID: "nativeq:\(a.id):\(a.createdAt.timeIntervalSince1970)",
                    Session: groups["session:" + (a.primarySessionID ?? a.id)] ?? "session:" + (a.primarySessionID ?? a.id),
                    Title: engine.sessionName(for: a),
                    Body: body,
                    Agent: a.agent?.displayName ?? "Antigravity",
                    Project: a.projectName,
                    State: "待拍板",
                    Time: a.createdAt.timeIntervalSince1970,
                    Options: a.options.map(\.displayAction),
                    Choices: choices,
                    Question: a.title,
                    Quoted: true,
                    Route: route
                ))
            }
            var history = 0
            for c in cards.sorted(by: { $0.updatedAt > $1.updatedAt }) {
                if c.state != .pending { history += 1; if history > 100 { continue } }
                entries.append(Self.entry(for: c, session: groups[c.mergeKey!] ?? c.mergeKey!, engine: engine))
            }
            let reader = self.reader
            let recent = Array(sessions.sorted { $0.updatedAt > $1.updatedAt }.prefix(60))
            let bodies = await Task.detached(priority: .utility) {
                recent.map { s in s.transcriptPath.flatMap { reader.readLatestAssistantMessage(path: $0) } ?? s.displaySubtitle }
            }.value
            for (s, text) in zip(recent, bodies) {
                let name = engine.sessionName(sessionID: s.id, agent: s.agent, fallback: s.projectName)
                let state = Self.sessionState(s.status)
                entries.append(Entry(ID: sessionID(s), Session: "session:" + s.id, Title: name, Body: String(text.prefix(12000)), Agent: s.agent.displayName, Project: s.projectName, State: state, Time: s.updatedAt.timeIntervalSince1970))
            }
            entries.append(contentsOf: native.mobileEntries(shared))
            let used = store.sessions.compactMap { row in row.cwd.map { (nativePath($0), row.updatedAt) } }
                + native.sessions.map { ($0.cwd, $0.updatedAt) }
            return Response(Items: entries, Recent: Self.recent(used, among: projects), CanAsk: true, Pulse: Self.talk(engine, full: false))
        }
        if let a = nativeQuestions.first(where: { "nativeq:\($0.id):\($0.createdAt.timeIntervalSince1970)" == req.ID }) {
            if engine.replyDeliveryMode == .background {
                let cwd = a.options.first?.targetCWD
                    ?? a.primarySessionID.flatMap { sid in store.sessions.first(where: { $0.id == sid })?.cwd }
                guard let cwd, projects.contains(nativePath(cwd)) else {
                    return Response(Error: T("这个项目没有开放给手机，请在 Mac 上回复。", "This project is not shared with the phone. Reply on the Mac."))
                }
            }
            if req.Action == "option", let i = Int(req.Option), a.options.indices.contains(i) {
                engine.answerNativeQuestion(option: a.options[i], item: a)
                return Response()
            }
            if req.Action == "reply", !req.Text.isEmpty {
                guard req.Text.utf8.count <= 16_000 else { return Response(Error: T("指令过长", "The message is too long")) }
                if let reason = engine.refusal(for: req.Text) { return Response(Error: reason) }
                engine.replyNativeQuestion(req.Text, item: a)
                return Response()
            }
        }
        if let c = cards.first(where: { Self.cardID($0) == req.ID && $0.state == .pending }) {
            if engine.replyDeliveryMode == .background {
                guard !engine.pendingDeliveries.contains(c.id) else { return Response(Error: T("正在发送，请勿重复提交。", "Already sending. Do not submit again.")) }
                if req.Action == "reply" || (Int(req.Option).map { c.options.indices.contains($0) && c.options[$0].kind == .reply } == true) {
                    guard let cwd = Self.project(of: c.sessionID, at: c.cwd, in: NativeSessions.shared.sessions), projects.contains(cwd) else { return Response(Error: T("这个项目没有开放给手机，请在 Mac 上回复。", "This project is not shared with the phone. Reply on the Mac.")) }
                }
            }
            if req.Action == "option", let i = Int(req.Option), c.options.indices.contains(i) {
                engine.executeOption(c.options[i], onCardID: c.id)
                return outcome(of: c)
            }
            if req.Action == "reply", !req.Text.isEmpty {
                engine.replyCustom(req.Text, onCardID: c.id)
                return outcome(of: c)
            }
        }
        if req.Action == "reply", !req.Text.isEmpty {
            if let a = live.first(where: { "gate:" + $0.id == req.ID }) {
                if engine.replyDeliveryMode == .background {
                    guard let cwd = Self.project(of: a.primarySessionID, at: engine.awaitingProject(for: a), in: NativeSessions.shared.sessions), projects.contains(cwd) else { return Response(Error: T("这个项目没有开放给手机，请在 Mac 上回复。", "This project is not shared with the phone. Reply on the Mac.")) }
                }
                engine.replyToAttention(req.Text, item: a)
                return Response()
            }
            if let s = sessions.first(where: { sessionID($0) == req.ID }) {
                if engine.replyDeliveryMode == .background {
                    guard s.agent == .agy,
                          s.status == .done || s.status == .idle || s.status == .error,
                          SessionMetadataResolver.shared.extractAntigravityConversationID(sessionID: s.id, transcriptPath: s.transcriptPath) != nil else {
                        return Response(Error: T("未找到可后台发送的原生会话，请在 Mac 核对。", "No session to send to in the background. Check on the Mac."))
                    }
                    guard let cwd = s.cwd, projects.contains(nativePath(cwd)) else {
                        return Response(Error: T("这个项目没有开放给手机，请在 Mac 上回复。", "This project is not shared with the phone. Reply on the Mac."))
                    }
                    guard req.Text.utf8.count <= 16_000 else { return Response(Error: T("指令过长", "The message is too long")) }
                    if let reason = engine.refusal(for: req.Text) { return Response(Error: reason) }
                }
                let outcome = await store.deliverVisibleReply(req.Text, session: s, agent: s.agent, sessionID: s.id, projectName: s.projectName, cwd: s.cwd, transcriptPath: s.transcriptPath, hostApp: s.hostApp, hadLiveGate: false)
                return Response(Error: outcome.didDeliverAsBubble ? "" : T("没有送到会话。文字已复制到 Mac 的剪贴板。", "Not delivered. The text is on the Mac’s clipboard."))
            }
        }
        return Response(Error: T("事项已变化或会话不可回复，请刷新", "The question changed or cannot be answered. Refresh."))
    }
}

extension NativeSessions {
    /// Only the configured project can create or resume through this transport.
    /// Gate and card replies keep their own host-specific paths.
    func handleMobile(_ request: MobileBridge.Request, root: String) -> MobileBridge.Response {
        do {
            guard nativePath(root) == root else { return .init(Error: T("项目目录已变化，请重新连接", "The project folder changed. Connect again.")) }
            guard request.Text.utf8.count <= 16_000 else { return .init(Error: T("指令过长", "The message is too long")) }
            if request.Action == "nativeNew", request.ID == root {
                let id = try send(provider: request.Option, cwd: root, sessionID: nil, prompt: request.Text)
                return .init(Selected: "session:" + id)
            }
            guard let session = sessions.first(where: { $0.mobileID == request.ID && $0.cwd == root }) else {
                return .init(Error: T("会话已变化，请刷新后重试", "The session changed. Refresh and try again."))
            }
            switch request.Action {
            case "stop" where session.busy && session.daemon == nil:
                stop(session.id)
            case "reply" where session.canReply:
                try send(provider: session.provider, cwd: root, sessionID: session.id, prompt: request.Text)
            default: return .init(Error: T("当前操作不可用，请刷新", "This is not available now. Refresh."))
            }
            return .init(Selected: "session:" + session.id)
        } catch { return .init(Error: error.localizedDescription) }
    }

    func mobileEntries(_ shared: [NativeSession]) -> [MobileBridge.Entry] {
        var heads = [MobileBridge.Entry]()
        var older = [MobileBridge.Entry]()
        var seen = Set<String>()
        for session in shared.prefix(30) {
            guard seen.insert(session.hostID ?? session.id).inserted else { continue }
            var turns = [(NativeMessage, String)]()
            let start = session.messages.indices.reversed().lazy.filter { session.messages[$0].role == "user" }.prefix(31).last ?? 0
            for message in session.messages[start...] {
                if message.role == "user" { turns.append((message, "")) }
                else if !turns.isEmpty {
                    let i = turns.count - 1
                    if !turns[i].1.isEmpty { turns[i].1 += "\n\n" }
                    turns[i].1 += message.text
                }
            }
            let last = turns.popLast()
            let group = "session:" + session.id
            let agent = session.provider == "codex" ? "Codex" : "Claude"
            let project = URL(fileURLWithPath: session.cwd).lastPathComponent
            let state = MobileBridge.phoneState(progress(session))
            let text = [session.error, last?.1].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
            heads.append(.init(ID: session.mobileID, Session: group, Title: String((last?.0.text ?? session.title).prefix(1000)),
                               Body: String((text.isEmpty ? state : text).prefix(12000)), Agent: agent, Project: project,
                               State: state, Time: session.updatedAt.timeIntervalSince1970,
                               CanReply: session.canReply && !blocked(session), CanStop: session.busy && session.daemon == nil && session.state != "正在停止",
                               Access: session.inheritedAccess, Question: String(session.title.prefix(300)),
                               Asked: last.map { String($0.0.text.prefix(1000)) }, Quoted: last?.1.isEmpty == false))
            for (user, answer) in turns.suffix(30) {
                older.append(.init(ID: "history:native:\(session.id):\(user.id)", Session: group,
                                   Title: String(user.text.prefix(1000)), Body: String(answer.prefix(12000)),
                                   Agent: agent, Project: project, State: "历史记录",
                                   Time: min(user.date.timeIntervalSince1970, session.updatedAt.timeIntervalSince1970 - 0.001),
                                   CanReply: false, CanStop: false))
            }
        }
        return heads + older.sorted { $0.Time > $1.Time }.prefix(100)
    }
}
