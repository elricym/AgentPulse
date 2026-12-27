import Foundation

/// What a session reported, what Pulse made of it, and the card it led to.
struct SessionNews: Codable, Equatable {
    enum Verdict: String, Codable {
        case nothing, asked, handled
        /// The session went on before Pulse had read it.
        case movedOn
    }
    let session: String
    let agent: AgentKind
    let project: String
    let title: String
    var failed = false
    /// Nil while Pulse is still reading it.
    var verdict: Verdict?
    /// The card in Decisions. Its state is looked up when it is shown, so it is always the current one.
    var card: String?
    var question: String?
}

/// One entry in the conversation with Pulse. AgentPulse keeps them all, so the conversation outlives any one CLI.
struct PulseMessage: Codable, Identifiable, Equatable {
    enum Role: String, Codable {
        case user, master
        /// A session stopped, asked something or failed.
        case session
        /// What the user did on a card. Only Pulse reads these, because the card itself shows it.
        case action
    }
    var id = UUID().uuidString
    let role: Role
    let text: String
    var createdAt = Date()
    /// The decision the user was asking about, when they asked from its card.
    var about: String? = nil
    /// Why there is no answer to this message.
    var problem: String? = nil
    /// Cards Pulse wrote in this answer, which wait for the user. They stay with the question until there is an answer.
    var drafts: [String]? = nil
    var news: SessionNews? = nil
    /// The CLI conversations that already know this entry.
    var told: Set<String>? = nil

    /// The cards to show here. An answer that is still being written brings its own.
    var cards: [String] { role == .user && problem == nil ? [] : drafts ?? [] }
}

/// One answer. The user can stop it at any time, also while it still waits for something else to finish.
final class ChatTurn: @unchecked Sendable {
    /// Which answer is current, readable from any thread.
    final class Current: @unchecked Sendable {
        private let lock = NSLock()
        private var value: ChatTurn?
        var turn: ChatTurn? {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    let message: PulseMessage, card: MasterDecisionCard?
    private let lock = NSLock()
    private var running = false, stopped = false
    /// Set on the main actor when the user sees how it went.
    var isFinished = false

    init(_ message: PulseMessage, about card: MasterDecisionCard?) { (self.message, self.card) = (message, card) }

    var isRunning: Bool { lock.withLock { running } }
    var isStopped: Bool { lock.withLock { stopped } }
    /// False when it was stopped before its time came. The model is not called then.
    func begin() -> Bool { lock.withLock { running = !stopped; return running } }
    func end() { lock.withLock { running = false } }
    /// Returns whether something is running that has to be ended.
    func stop() -> Bool { lock.withLock { stopped = true; return running } }
}

/// The one conversation with Pulse. Sessions report into it, reviews branch off it, and the user talks in it. It is
/// never reset: the CLI shortens what the model sees, and nothing here is deleted.
@MainActor final class PulseChat: ObservableObject {
    @Published private(set) var messages: [PulseMessage]
    @Published fileprivate(set) var isReplying = false
    /// What Pulse is looking at while the user waits.
    @Published fileprivate(set) var activity: String?
    private let database: MasterDatabase
    /// The message being answered. Nobody else should read it as something already said.
    fileprivate(set) var answering: String?
    /// All cards of that message, also from earlier tries, and those of earlier tries that Pulse has not come back to.
    var cardsOfAnswer: [String] { answering.flatMap { id in messages.first { $0.id == id }?.drafts } ?? [] }
    var leftover = Set<String>()

    init(database: MasterDatabase) {
        self.database = database
        messages = database.loadChatMessages()
        // Whatever was being read when the app quit will not be read any more.
        for index in messages.indices where messages[index].news?.verdict == nil && messages[index].news != nil {
            messages[index].news?.verdict = .movedOn
        }
        // The app quit during the last answer. Nobody is working on it any more, so the user can try again.
        if let last = messages.last(where: { $0.role == .user || $0.role == .master }), last.role == .user, last.problem == nil {
            change(last.id) { $0.problem = T("Agent Pulse 退出了，没有得到回答。", "Agent Pulse quit before there was an answer.") }
        }
    }

    /// The newest entry that is shown.
    var last: PulseMessage? { messages.last { $0.role != .action } }

    fileprivate func add(_ message: PulseMessage) {
        messages.append(message)
        database.saveChatMessages([message])
    }
    fileprivate func change(_ id: String, _ edit: (inout PulseMessage) -> Void) {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        edit(&messages[index])
        database.saveChatMessages([messages[index]])
    }
    /// Remembers a card Pulse wrote at once, so it is not lost when the answer fails or the app quits.
    func keep(_ card: String, insteadOf old: String? = nil) {
        guard let answering else { return }
        change(answering) { $0.drafts = ($0.drafts ?? []).filter { $0 != old } + [card] }
    }
    fileprivate func remove(_ id: String) {
        messages.removeAll { $0.id == id }
        database.deleteChatMessage(id)
    }

    /// The conversation as it is shown. Reports that follow each other belong together, so many quiet ones take one line.
    enum Block: Identifiable, Equatable {
        case message(PulseMessage), news([PulseMessage])
        var id: String {
            switch self {
            case .message(let message): message.id
            case .news(let group): "news-" + (group.first?.id ?? "")
            }
        }
    }
    nonisolated static func blocks(_ messages: [PulseMessage]) -> [Block] {
        var blocks = [Block]()
        for message in messages where message.role != .action {
            guard message.role == .session else { blocks.append(.message(message)); continue }
            if case .news(let group)? = blocks.last { blocks[blocks.count - 1] = .news(group + [message]) } else { blocks.append(.news([message])) }
        }
        return blocks
    }

    // MARK: What each CLI conversation knows

    /// Everything a CLI conversation has not been told, or all there is for a new one. Unanswered messages are left
    /// out, and so is news that Pulse is still reading.
    func unseen(by conversation: String?) -> [PulseMessage] {
        messages.filter { entry in
            entry.problem == nil && entry.id != answering && !(entry.news != nil && entry.news?.verdict == nil)
                && conversation.map { entry.told?.contains($0) != true } ?? true
        }
    }
    func tell(_ entries: some Sequence<String>, to conversation: String) {
        let ids = Set(entries)
        var changed = [PulseMessage]()
        for index in messages.indices where ids.contains(messages[index].id) {
            messages[index].told = (messages[index].told ?? []).union([conversation])
            changed.append(messages[index])
        }
        database.saveChatMessages(changed)
    }
    /// News is on its way into the conversation. It counts as told once it is there.
    fileprivate var isWriting = false

    /// Everything that was said and reported, to be looked up like a session once it is out of sight for the CLI.
    var record: [NativeMessage] {
        messages.filter { $0.id != answering }.map { entry in
            switch entry.role {
            case .user: .init(id: entry.id, role: "user", text: entry.text, date: entry.createdAt)
            case .master: .init(id: entry.id, role: "assistant", text: entry.text, date: entry.createdAt)
            case .session, .action: .init(id: entry.id, role: "log", text: MasterPrompts.line(entry), date: entry.createdAt)
            }
        }
    }

    // MARK: What sessions report

    func report(_ event: TriageEngine.LiveSessionEvent, _ row: TrackedSession) {
        guard !messages.contains(where: { $0.id == event.gateID }) else { return }
        add(PulseMessage(id: event.gateID, role: .session, text: row.outcome ?? row.goal ?? "", createdAt: event.createdAt,
                         news: SessionNews(session: row.id, agent: row.agent, project: row.project, title: row.title, failed: row.failed)))
    }
    func settle(_ id: String, _ verdict: SessionNews.Verdict, card: MasterDecisionCard?) {
        change(id) {
            $0.news?.verdict = verdict
            $0.news?.card = card?.id
            $0.news?.question = card?.headline
        }
    }
    func note(_ action: String) { add(PulseMessage(role: .action, text: action)) }

    /// The cards from before sessions reported here, so the conversation does not start empty.
    func adopt(_ cards: [(card: MasterDecisionCard, title: String, text: String)]) {
        guard !messages.contains(where: { $0.role == .session }) else { return }
        let old = cards.compactMap { item -> PulseMessage? in
            guard let session = item.card.sessionID, let agent = item.card.agent, item.card.isPulseDraft != true else { return nil }
            return PulseMessage(id: "card-" + item.card.id, role: .session, text: item.text, createdAt: item.card.eventCreatedAt ?? item.card.createdAt,
                                news: SessionNews(session: session, agent: agent, project: item.card.projectName, title: item.title, failed: item.card.eventKind == "error",
                                                  verdict: item.card.state == .autoHandled ? .handled : .asked, card: item.card.id, question: item.card.headline))
        }
        messages = (messages + old).sorted { $0.createdAt < $1.createdAt }
        database.saveChatMessages(old)
    }

    #if DEBUG
    func showSample(_ sample: [PulseMessage], activity: String? = nil) {
        messages = sample
        self.activity = activity
        isReplying = activity != nil
    }
    #endif
}

extension WorkstreamEngine {
    /// Long enough for several lookups. The user can stop it at any time.
    nonisolated static let answerLimit: TimeInterval = 180

    /// Asking about a decision must never carry it out, so such a turn can only read.
    /// False when the question is empty or Pulse is still busy with another one. Nothing is asked then.
    @discardableResult
    func askAbout(_ card: MasterDecisionCard, question: String) -> Bool {
        sendMasterMessage(question, about: card)
    }

    /// Sends a message again that got no answer.
    func retryMasterMessage(_ message: PulseMessage) {
        guard message.problem != nil, !chat.isReplying else { return }
        chat.remove(message.id)
        sendMasterMessage(message.text, leftover: message.drafts)
    }

    func stopMasterReply() {
        guard chat.isReplying, let turn = turns.turn, !turn.isStopped else { return }
        guard turn.stop() else { return finish(turn, .failure(.failed(""))) }
        // It may be just about to start its process, which cannot be ended before it is there.
        Task { @MainActor [chatBrain] in
            while turn.isRunning {
                chatBrain.stopTurn()
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    @discardableResult
    func sendMasterMessage(_ rawText: String, about card: MasterDecisionCard? = nil, leftover: [String]? = nil) -> Bool {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !chat.isReplying else { return false }
        if let card { cardAnswers[card.id, default: []].append(CardAnswer(question: text)) }
        let message = PulseMessage(role: .user, text: text, about: card?.headline, drafts: leftover), backend = brainBackend
        chat.add(message)
        chat.isReplying = true
        chat.activity = nil
        let turn = ChatTurn(message, about: card)
        turns.turn = turn
        lookupsLeft = Self.lookupsPerMessage
        currentTurnIsQuestion = card != nil
        chat.answering = message.id
        chat.leftover = Set(leftover ?? [])

        if isDemoMode {
            let reply = card?.options.first(where: \.isRecommended)?.basis ?? buildLocalBriefingFallback()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                self?.finish(turn, .success(.init(reply: reply, sessionID: nil, usedBackend: .codex)))
            }
            return true
        }
        let model = configuredModel(for: backend)
        guard let server = socketServer else {
            finish(turn, .failure(.failed(T("Pulse 没有启动，请重新打开 Agent Pulse。", "Pulse is not running. Open Agent Pulse again."))))
            return true
        }
        guard chatBrain.resolveActiveHarnessBackend(preferred: backend) != nil else {
            finish(turn, .failure(.failed(T("没有找到 \(backend.displayName)，请先安装，或在设置里换一个。", "\(backend.displayName) was not found. Install it, or choose another one in Settings."))))
            return true
        }
        guard !model.isEmpty else {
            finish(turn, .failure(.failed(T("还没有给 \(backend.displayName) 选模型，请到「设置 → 通用」选择。", "No model is chosen for \(backend.displayName). Choose one in Settings › General."))))
            return true
        }

        let run = runTurn
        chatQueue.async { [weak self] in
            // It begins only once it is put together. Until then a stop has nothing to end, and nothing is sent.
            guard !turn.isStopped, var next = self?.input(for: turn, backend, model, server, startingOver: false), turn.begin() else { return }
            var result = run(next.input, backend)
            // Nothing was sent, because there was no conversation to send it to.
            if case .failure(.lost) = result, !turn.isStopped, let fresh = self?.input(for: turn, backend, model, server, startingOver: true), !turn.isStopped {
                next = fresh
                result = run(next.input, backend)
            }
            turn.end()
            Task { @MainActor [weak self, told = next.told] in self?.finish(turn, result, told: told) }
        }
        return true
    }

    /// Put together when its time comes. What was written back or reported while the message waited counts as well.
    private nonisolated func input(for turn: ChatTurn, _ backend: MasterBrainBackend, _ model: String, _ server: MasterSocketServer,
                                   startingOver: Bool) -> (input: LocalCLIBrain.HarnessTurnInput, told: [String]) {
        DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                let session = startingOver ? nil : database.chatSession(for: backend), unseen = chat.unseen(by: session)
                // A question about a card is about that card. Its session can still be looked up.
                let state = turn.card == nil ? pulseState() : ""
                return (.init(promptBody: MasterPrompts.log(unseen) + MasterPrompts.userMessage(turn.message.text, about: turn.card, state: state),
                              workspaceDir: database.chatWorkspaceURL.path, mcpScriptPath: mcpScriptPath, socketPath: server.socketPath, controlToken: server.chatToken,
                              model: model, existingSessionID: session, hasPreviousTurn: session != nil, timeout: Self.answerLimit, channel: .chat), unseen.map(\.id))
            }
        }
    }

    private func finish(_ turn: ChatTurn, _ result: Result<LocalCLIBrain.HarnessTurnOutput, LocalCLIBrain.TurnFailure>, told: [String] = []) {
        guard !turn.isFinished else { return }
        turn.isFinished = true
        let message = turn.message, card = turn.card
        // An answer that arrived just before the end is not shown either.
        let result = turn.isStopped ? .failure(.failed(T("已停止。", "Stopped."))) : result
        chat.isReplying = false
        chat.answering = nil
        chat.activity = nil
        currentTurnIsQuestion = false
        let answer = try? result.get()
        if let card, let index = cardAnswers[card.id]?.indices.last {
            cardAnswers[card.id]?[index].answer = answer?.reply ?? T("Pulse 没有给出回答。可以打开原窗口核对。", "Pulse did not answer. Check the original window.")
        }
        switch result {
        case .success(let output):
            let reply = PulseMessage(role: .master, text: output.reply, drafts: chat.messages.first { $0.id == message.id }?.drafts)
            chat.add(reply)
            if reply.drafts != nil { chat.change(message.id) { $0.drafts = nil } }
            if let session = output.sessionID, !session.isEmpty {
                database.saveChatSession(session, for: output.usedBackend)
                chat.tell(told + [message.id, reply.id], to: session)
                keepUp(contextTokens: output.contextTokens)
            }
        case .failure(let failure):
            let reason: String
            switch failure {
            case .timedOut: reason = T("等了 3 分钟还没有回答。", "No answer after 3 minutes.")
            case .failed(let text): reason = text
            case .lost: reason = T("没有给出回答。", "No answer came back.")
            }
            chat.change(message.id) { $0.problem = reason }
            turnAwayLateCalls()
        }
    }

    // MARK: Reviews

    /// Pulse is done with an event, or never needed to read it. The card it led to says how it went.
    func settleNews(_ event: TriageEngine.LiveSessionEvent) {
        let card = feedItems.last { $0.sessionID == event.sessionID && $0.isPulseDraft != true && ($0.eventCreatedAt ?? $0.createdAt) >= event.createdAt }
        let verdict: SessionNews.Verdict = card.map { $0.state == .autoHandled ? .handled : .asked }
            ?? (hasSessionContinued(sessionID: event.sessionID, since: event.createdAt) ? .movedOn : .nothing)
        chat.settle(event.gateID, verdict, card: card)
    }

    /// How long a conversation may get before it is shortened. Answers take longer the more there is to read.
    nonisolated static let longContext = 60_000
    /// News waits until there is this much of it. Every turn carries what is still waiting, so nothing is missed.
    nonisolated static let newsPerUpdate = 20

    /// Between messages: writes news back into the conversation, and shortens one that has grown long. Neither asks
    /// the user to wait for a review. Claude and Antigravity shorten theirs by themselves.
    func keepUp(contextTokens: Int?) {
        let backend = brainBackend
        guard backend == .codex, !chat.isReplying, !chat.isWriting, !isDemoMode, let server = socketServer, let session = database.chatSession(for: backend) else { return }
        let news = chat.unseen(by: session), shorten = (contextTokens ?? 0) > Self.longContext
        guard news.count >= Self.newsPerUpdate || shorten else { return }
        chat.isWriting = true
        let input = LocalCLIBrain.HarnessTurnInput(promptBody: MasterPrompts.log(news), workspaceDir: database.chatWorkspaceURL.path, mcpScriptPath: mcpScriptPath,
            socketPath: server.socketPath, controlToken: server.chatToken, model: configuredModel(for: backend), existingSessionID: session,
            hasPreviousTurn: true, timeout: 60, channel: .chat)
        let update = self.updateConversation
        chatQueue.async { [weak self] in
            let isThere = update(input, shorten)
            // Before the next message is put together. If this failed or the app quits, the news is told again instead of lost.
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    self?.chat.isWriting = false
                    if isThere { self?.chat.tell(news.map(\.id), to: session) }
                }
            }
        }
    }

    /// Shown while the user waits, so a slow answer is not a silent one.
    func showLookup(_ request: MasterControlRequest) {
        guard chat.isReplying else { return }
        if request.command.lowercased() == "read_session" {
            let title = request.sessionId.flatMap { id in sessionRows().first { $0.id == id }?.title } ?? T("一个会话", "a session")
            chat.activity = T("正在看「\(title)」", "Reading “\(title)”")
        } else if let query = request.query, !query.isEmpty {
            chat.activity = T("正在搜索「\(query)」", "Searching for “\(query)”")
        } else {
            chat.activity = T("正在看会话列表", "Looking through the sessions")
        }
    }
}
