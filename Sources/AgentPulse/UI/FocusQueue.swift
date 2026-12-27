import AppKit
import Combine
import SwiftUI

/// One open question, either a decision card or a conversation Master is still reading.
struct FocusItem: Identifiable, Equatable {
    let id: String
    /// The provisional item this one replaced.
    var replaces: String?
    var card: MasterDecisionCard?
    var attention: MasterAttentionItem?
    /// A reply is on its way and the question stays open until it lands.
    var sending = false

    /// Opening the window and leaving it alone are offered for every question, so they are not listed here.
    var options: [MasterActionOption] {
        if let card {
            return Array(card.options.filter { $0.kind != .focus && $0.kind != .dismiss }.prefix(3))
        }
        if let attention, attention.isNativeQuestion {
            return Array(attention.options.filter { $0.kind != .focus && $0.kind != .dismiss }.prefix(4))
        }
        return []
    }
    /// The card's own words for leaving it alone, such as "do not run the tests this time".
    var dismissal: MasterActionOption? { card?.options.first { $0.kind == .dismiss } }
    var recommended: MasterActionOption? { options.first(where: \.isRecommended) }
    var title: String { card?.headline ?? attention?.title ?? "" }
    var agent: AgentKind? { card?.agent ?? attention?.agent }
    var projectName: String { card?.projectName ?? attention?.projectName ?? "" }
    /// A host-native question/approval prompt (e.g. `ask_question` / `AskUserQuestion`).
    var isNativePrompt: Bool {
        card == nil && attention != nil && !(attention?.isAwaitingMaster ?? false)
    }
    /// True when the native prompt's options can be selected directly via AX (Antigravity single-select `ask_question`).
    var isInteractiveNativePrompt: Bool {
        card == nil && attention?.isNativeQuestion == true
    }
}

/// What the user picked, kept with the exact text so a failed send never loses it.
struct FocusChoice: Identifiable, Equatable {
    /// The card that carries the result.
    let id: String
    let itemID: String
    let title: String
    let projectName: String
    let agent: AgentKind?
    let label: String
    /// The text sent to the conversation. Empty for an action that sends nothing.
    let text: String
    let isTyped: Bool
    let date: Date
    /// Words still in the reply field when the question was closed another way.
    var unsent = ""
}

/// Order, position and drafts of the decision queue. It never answers anything by itself.
struct FocusQueue: Equatable {
    enum Page: Equatable {
        case decide
        case record
        case result(String)
    }
    enum Step: Equatable { case past, current, waiting, later }

    private(set) var items: [FocusItem] = []
    private(set) var later: Set<String> = []
    private(set) var choices: [FocusChoice] = []
    private(set) var round: [String] = []
    private(set) var currentID: String?
    private(set) var lastSnoozed: String?
    var drafts: [String: String] = [:]
    var page: Page = .decide

    var open: [FocusItem] { items.filter { !later.contains($0.id) && !$0.sending } }
    var snoozed: [FocusItem] { items.filter { later.contains($0.id) } }
    var current: FocusItem? { open.first { $0.id == currentID } ?? open.first }
    var remaining: Int { items.filter { !$0.sending }.count }
    var isEmpty: Bool { items.isEmpty && choices.isEmpty }
    var steps: [Step] {
        let shown = page == .decide ? current?.id : nil
        return round.map { id in
            if id == shown { return .current }
            if later.contains(id) { return .later }
            return items.contains { $0.id == id && !$0.sending } ? .waiting : .past
        }
    }

    /// Takes the engine's open questions. The one on screen keeps its place while others come and go.
    mutating func sync(_ fresh: [FocusItem]) {
        for item in fresh {
            guard let old = item.replaces, items.contains(where: { $0.id == old }), !items.contains(where: { $0.id == item.id }) else { continue }
            if let draft = drafts.removeValue(forKey: old) { drafts[item.id] = draft }
            if later.remove(old) != nil { later.insert(item.id) }
            if currentID == old { currentID = item.id }
            if let index = round.firstIndex(of: old) { round[index] = item.id }
            if let index = items.firstIndex(where: { $0.id == old }) { items[index] = item }
        }
        let started = items.isEmpty && !fresh.isEmpty
        let before = open.map(\.id)
        let latest = Dictionary(fresh.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // A send that came back leaves the question open again, with the typed text restored.
        for item in items where item.sending && latest[item.id]?.sending == false {
            guard let index = choices.lastIndex(where: { $0.itemID == item.id || $0.id == item.id }) else { continue }
            let choice = choices.remove(at: index)
            if choice.isTyped, drafts[item.id, default: ""].isEmpty { drafts[item.id] = choice.text }
            if page == .result(choice.id) {
                page = .decide
                currentID = item.id
            }
        }
        let known = Set(items.map(\.id))
        items = items.compactMap { latest[$0.id] } + fresh.filter { !known.contains($0.id) }
        let ids = Set(items.map(\.id))
        later.formIntersection(ids)
        drafts = drafts.filter { ids.contains($0.key) }
        if let id = lastSnoozed, !later.contains(id) { lastSnoozed = nil }
        if started { round = [] }
        round += items.map(\.id).filter { !round.contains($0) }
        settle(after: before)
    }

    /// Keeps the position when the current question closes: the one after it moves up.
    private mutating func settle(after before: [String]) {
        let ids = open.map(\.id)
        if let id = currentID, ids.contains(id) { return }
        let index = currentID.flatMap(before.firstIndex(of:)) ?? 0
        currentID = before[min(index, before.count)...].first(where: ids.contains) ?? ids.first
    }

    mutating func record(_ choice: FocusChoice, advance: Bool) {
        choices.removeAll { $0.itemID == choice.itemID }
        choices.append(choice)
        if choices.count > 40 { choices.removeFirst() }
        drafts[choice.itemID] = nil
        page = advance ? .decide : .result(choice.id)
    }

    /// Sets the question aside. It stays open and the conversation hears nothing.
    mutating func snooze(_ id: String) {
        guard open.contains(where: { $0.id == id }) else { return }
        let before = open.map(\.id)
        later.insert(id)
        lastSnoozed = id
        settle(after: before)
    }

    mutating func show(_ id: String) {
        guard items.contains(where: { $0.id == id }) else { return }
        later.remove(id)
        if lastSnoozed == id { lastSnoozed = nil }
        currentID = id
        page = .decide
    }

    mutating func undoSnooze() {
        if let id = lastSnoozed { show(id) }
    }

    mutating func forgetSnooze(_ id: String) {
        if lastSnoozed == id { lastSnoozed = nil }
    }
}

/// How far a choice is known to have got. Reaching the conversation is not the same as finishing the work.
enum CardReceipt: Equatable {
    case sending, delivered, queued, unknown, expired
    case failed(String)
    /// Closed on this Mac without sending anything.
    case closed(String)

    init(card: MasterDecisionCard, sending: Bool, problem: String?) {
        if sending { self = .sending; return }
        if let problem { self = .failed(problem); return }
        if card.state == .expired { self = .expired; return }
        if card.state == .autoHandled { self = .delivered; return }
        switch MobileBridge.cardState(card.chosenOptionLabel) {
        case "正在发送": self = .sending
        case "已发送": self = .delivered
        case "已排队": self = .queued
        case "结果未确认": self = .unknown
        case NativeSession.unsent:
            self = .failed(T("没有送到会话。文字已复制到剪贴板，可以在原窗口粘贴。", "Not delivered. The text is on the clipboard, ready to paste in the original window."))
        case let label: self = .closed(label)
        }
    }

    var title: String {
        switch self {
        case .sending: return T("正在发送", "Sending")
        case .delivered: return T("已送到会话", "Delivered")
        case .queued: return T("已排队", "Queued")
        case .unknown: return T("送达未确认", "Delivery not confirmed")
        case .expired: return T("已过时", "Expired")
        case .failed: return T("没有送到会话", "Not delivered")
        case .closed: return T("已处理", "Handled")
        }
    }

    var detail: String {
        switch self {
        case .sending: return T("还没有确认会话收到这条消息。", "The conversation has not confirmed it yet.")
        case .delivered: return T("会话已经收到。任务是否完成，以会话里的结果为准。", "The conversation has it. Whether the work is done shows up there.")
        case .queued: return T("会话完成当前任务后会处理。", "The conversation will take it after its current turn.")
        case .unknown: return T("先到原窗口核对，避免重复发送。", "Check the original window before sending again.")
        case .expired: return T("会话已经往下走了，这项不再需要回答。", "The conversation has moved on.")
        case .failed(let reason): return reason
        case .closed: return T("没有向会话发送消息。", "Nothing was sent to the conversation.")
        }
    }

    var color: Color {
        switch self {
        case .delivered: return Nocturne.settled
        case .failed, .unknown: return Nocturne.alert
        default: return Nocturne.warm
        }
    }
}

/// Keys of the decision queue. Typing, composing and modified keys always go to whoever owns them.
enum FocusKey: Equatable {
    case choose(Int)
    case reply, snooze, ignore, openWindow, next, back

    static func read(characters: String?, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false,
                     isEditing: Bool = false, isComposing: Bool = false, page: FocusQueue.Page = .decide) -> FocusKey? {
        guard !isComposing, !isRepeat,
              modifiers.intersection([.command, .control, .option, .shift]).isEmpty else { return nil }
        if keyCode == 53 { return .back }
        guard !isEditing else { return nil }
        // Chinese input sources turn the backtick into a middle dot.
        let key = keyCode == 50 ? "`" : characters?.lowercased() ?? ""
        switch (page, key) {
        case (.decide, "1"): return .choose(0)
        case (.decide, "2"): return .choose(1)
        case (.decide, "3"): return .choose(2)
        case (.decide, "4"): return .choose(3)
        case (.decide, "0"): return .ignore
        case (.decide, "r"): return .reply
        case (.decide, "s"): return .snooze
        case (.decide, "`"), (.result, "`"): return .openWindow
        case (.decide, _) where keyCode == 126: return .snooze
        case (.result, _) where keyCode == 36 || keyCode == 76: return .next
        default: return nil
        }
    }
}

/// Connects the queue to the engine. The view and the keyboard go through the same actions.
@MainActor
final class FocusDesk: ObservableObject {
    enum Reading: Equatable { case excerpt, payload }

    @Published var queue = FocusQueue()
    @Published var reading: Reading?
    /// The field asks Pulse instead of replying to the conversation.
    @Published var isAsking = false
    @Published var isEditing = false
    @Published private(set) var problem: String?
    @Published var advancesAfterChoice: Bool {
        didSet { UserDefaults.standard.set(advancesAfterChoice, forKey: "agentpulse.focus.advance") }
    }
    /// The body fits without scrolling, so a swipe up can only mean "later".
    var bodyFits = true
    var onOpenWindow: () -> Void = {}

    let engine: WorkstreamEngine
    private var updates = Set<AnyCancellable>()

    init(engine: WorkstreamEngine) {
        self.engine = engine
        advancesAfterChoice = UserDefaults.standard.bool(forKey: "agentpulse.focus.advance")
        // @Published emits before the value is stored. Read it on the next turn of the main queue.
        engine.$feedItems.map { _ in () }
            .merge(with: engine.$attentionItems.map { _ in () }, engine.$pendingDeliveries.map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.sync() }
            .store(in: &updates)
        sync()
    }

    func sync() {
        let cards = engine.pendingCards.map { card in
            FocusItem(id: card.id, replaces: engine.supersededID(for: card.id), card: card,
                      sending: engine.pendingDeliveries.contains(card.id))
        }
        let reading = engine.attentionItems.filter {
            ($0.isAwaitingMaster && !$0.isTentative) || ($0.id.hasPrefix("decision:") && $0.severity == .decision)
        }.map { FocusItem(id: $0.id, attention: $0) }
        var next = queue
        next.sync(reading + cards)
        if next.current?.id != queue.current?.id { leaveItem() }
        if next != queue { queue = next }
    }

    private func leaveItem() {
        reading = nil
        problem = nil
        isAsking = false
    }

    var draft: Binding<String> {
        let id = queue.current?.id ?? ""
        return Binding(get: { [weak self] in self?.queue.drafts[id] ?? "" },
                       set: { [weak self] in self?.queue.drafts[id] = $0 })
    }

    func receipt(for choice: FocusChoice) -> CardReceipt {
        guard let card = engine.feedItems.first(where: { $0.id == choice.id }) else { return .unknown }
        return CardReceipt(card: card, sending: engine.pendingDeliveries.contains(card.id), problem: engine.deliveryErrors[card.id])
    }

    // MARK: Actions

    func choose(_ index: Int) {
        guard let item = queue.current, item.options.indices.contains(index) else { return }
        let option = item.options[index]
        if let card = item.card {
            engine.executeOption(option, onCardID: card.id)
            settle(item, cardID: card.id, label: option.label,
                   text: option.kind == .reply ? option.instruction(fallback: option.label) : "", isTyped: false)
        } else if item.isInteractiveNativePrompt, let attention = item.attention {
            engine.answerNativeQuestion(option: option, item: attention)
            leaveItem()
            sync()
        }
    }

    /// Closes the question. The conversation hears nothing.
    func ignore() {
        guard let item = queue.current else { return }
        if item.isNativePrompt, let attention = item.attention {
            engine.acknowledgeAttention(attention)
            leaveItem()
            sync()
            return
        }
        if let card = item.card { engine.dismissCard(card.id) }
        let cardID = item.card?.id ?? item.attention.flatMap { engine.closeAwaiting($0) }
        settle(item, cardID: cardID, label: T("不处理", "Left alone"), text: "", isTyped: false, closes: true)
    }

    func submit() {
        guard let item = queue.current else { return }
        if item.isNativePrompt && !item.isInteractiveNativePrompt { return }
        let text = queue.drafts[item.id, default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if item.isInteractiveNativePrompt, let attention = item.attention {
            queue.drafts[item.id] = nil
            engine.replyNativeQuestion(text, item: attention)
            isEditing = false
            leaveItem()
            sync()
            return
        }
        if isAsking {
            guard let card = item.card, !engine.isMasterReplying else { return }
            queue.drafts[item.id] = nil
            engine.askAbout(card, question: text)
            return
        }
        let target: String?
        if let card = item.card {
            engine.replyCustom(text, onCardID: card.id)
            target = card.id
        } else {
            target = item.attention.flatMap { engine.replyToAttention(text, item: $0) }
        }
        settle(item, cardID: target, label: text, text: text, isTyped: true)
    }

    /// The engine can refuse. The question then stays put, with the reason and the draft.
    private func settle(_ item: FocusItem, cardID: String?, label: String, text: String, isTyped: Bool, closes: Bool = false) {
        guard let cardID, let card = engine.feedItems.first(where: { $0.id == cardID }),
              card.state != .pending || engine.pendingDeliveries.contains(cardID) else {
            problem = cardID.flatMap { engine.deliveryErrors[$0] } ?? engine.lastBrainNote
                ?? T("没有执行，请到原窗口处理。", "Nothing was done. Use the original window.")
            return
        }
        isEditing = false
        let unsent = isTyped ? "" : queue.drafts[item.id, default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
        // Closing sends nothing, so there is no receipt to wait for.
        queue.record(FocusChoice(id: cardID, itemID: item.id, title: item.title, projectName: item.projectName,
                                 agent: item.agent, label: label, text: text, isTyped: isTyped, date: Date(), unsent: unsent),
                     advance: advancesAfterChoice || closes)
        leaveItem()
        sync()
    }

    /// Fills the field only. The user still reads, edits and sends it.
    func draftFromAdvice() {
        guard let item = queue.current, let option = item.recommended, option.kind == .reply else { return }
        isAsking = false
        let text = option.instruction(fallback: option.label)
        let typed = queue.drafts[item.id, default: ""]
        // Words already typed stay. The suggestion goes under them.
        queue.drafts[item.id] = typed.isEmpty || typed == text ? text : typed + "\n" + text
        isEditing = true
    }

    func snooze() {
        guard let id = queue.current?.id else { return }
        isEditing = false
        leaveItem()
        withAnimation(.easeOut(duration: 0.18)) { queue.snooze(id) }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            withAnimation(.easeOut(duration: 0.18)) { self?.queue.forgetSnooze(id) }
        }
    }

    func openWindow() {
        if case .result(let id) = queue.page {
            guard let card = engine.feedItems.first(where: { $0.id == id }) else { return }
            onOpenWindow()
            engine.focusSession(for: card)
            return
        }
        guard let item = queue.current else { return }
        onOpenWindow()
        if item.isNativePrompt, let attention = item.attention {
            engine.focus(attention: attention)
            engine.acknowledgeAttention(attention)
            leaveItem()
            sync()
            return
        }
        let cardID: String?
        if let card = item.card {
            cardID = engine.focusSession(for: card) ? card.id : nil
        } else {
            cardID = item.attention.flatMap { engine.focusSession(for: $0) }
        }
        // Without a window the question stays, with the reason on it.
        settle(item, cardID: cardID, label: T("打开了原窗口", "Opened the window"), text: "", isTyped: false, closes: true)
    }

    func next() {
        leaveItem()
        withAnimation(.easeOut(duration: 0.18)) { queue.page = .decide }
    }

    /// One step back. False when only closing the panel is left.
    func back() -> Bool {
        if isEditing { isEditing = false; return true }
        if reading != nil { reading = nil; return true }
        if queue.page != .decide { next(); return true }
        return false
    }

    func perform(_ key: FocusKey) -> Bool {
        switch key {
        case .choose(let index):
            guard let item = queue.current, item.options.indices.contains(index) else { return false }
            choose(index)
        case .reply:
            guard let current = queue.current, !current.isNativePrompt || current.isInteractiveNativePrompt else { return false }
            isEditing = true
        case .snooze:
            guard queue.current != nil else { return false }
            snooze()
        case .ignore:
            guard queue.current != nil else { return false }
            ignore()
        case .openWindow: openWindow()
        case .next: next()
        case .back: return back()
        }
        return true
    }
}
