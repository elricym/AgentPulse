import Foundation

/// The lasting conversation with Pulse, for the phone.
extension MobileBridge {
    /// The regular list carries only the last line. The messages are asked for while the conversation is open.
    struct Talk: Encodable, Equatable {
        struct Line: Encodable, Equatable {
            let ID, Text: String
            let Mine: Bool
            let Time: Double
            /// The decision it was asked about.
            var About: String?
            /// Why there is no answer.
            var Problem: String?
            /// Messages for sessions that wait for the user, as the cards in the list.
            var Drafts: [String]?
            /// Set when a session reported this. Text is then what it said, or what Pulse asked about it.
            var News: News?
        }
        struct News: Encodable, Equatable {
            let Agent, Project, Title, State: String
            /// The open question in the list. Left out once it is settled.
            var Card: String?
        }
        struct Report: Encodable, Equatable {
            let Text: String
            let Time: Double
        }
        var Replying: Bool
        /// The message being answered, so that a stop cannot end the answer to another one.
        var Answering: String?
        var Activity: String?
        var Last: String?
        var Time: Double?
        /// What a session reported after that. An older phone shows Last as words of Pulse, so it is not in there.
        var Report: Report?
        var Lines: [Line]?
    }

    nonisolated static let linesShown = 40, newsShown = 60, lineLength = 6_000

    /// A phone that does not know what sessions report would show it as words of Pulse, so it only gets those.
    static func talk(_ engine: WorkstreamEngine, full: Bool, withNews: Bool = true) -> Talk {
        let chat = engine.chat, words = chat.messages.filter { $0.role == .user || $0.role == .master }, last = words.last
        let said = Set(words.suffix(linesShown).map(\.id)), report = chat.last.flatMap { $0.news == nil ? nil : $0 }
        let news = Set(chat.messages.filter { withNews && $0.news != nil }.suffix(newsShown).map(\.id))
        let cards = full ? Dictionary(engine.feedItems.map { ($0.id, $0) }) { $1 } : [:]
        return Talk(Replying: chat.isReplying, Answering: chat.answering, Activity: chat.activity, Last: TrackedSession.line(last?.text),
                    Time: last?.createdAt.timeIntervalSince1970, Report: report.flatMap { report in
            TrackedSession.line([report.news?.title, report.text].compactMap { $0 }.joined(separator: "：")).map { .init(Text: $0, Time: report.createdAt.timeIntervalSince1970) }
        }, Lines: full ? chat.messages.filter { said.contains($0.id) || news.contains($0.id) }.map { message in
            let text = message.news?.question ?? message.text
            return .init(ID: message.id, Text: text.count > lineLength ? text.prefix(lineLength) + "…" : text, Mine: message.role == .user, Time: message.createdAt.timeIntervalSince1970,
                         About: message.about, Problem: message.problem, Drafts: message.cards.isEmpty ? nil : message.cards.map { "card:" + $0 }, News: message.news.map { news in
                let card = news.card.flatMap { cards[$0] }
                return .init(Agent: news.agent.displayName, Project: news.project, Title: news.title, State: news.state(card), Card: card?.state == .pending ? "card:" + card!.id : nil)
            })
        } : nil)
    }

    /// Nil when the request is about something else. Sending returns at once, and the answer comes with a later look.
    static func pulse(_ req: Request, engine: WorkstreamEngine) -> Response? {
        switch req.Action {
        case "pulse": break
        case "pulseStop":
            // By the time a stop arrives, Pulse may be on to the next message. An older phone does not say which one it means.
            guard !req.ID.isEmpty else { return Response(Error: T("请先更新手机上的 Agent Pulse，或在 Mac 上停止", "Update Agent Pulse on the phone, or stop it on the Mac")) }
            if req.ID == engine.chat.answering { engine.stopMasterReply() }
        case "pulseSend", "pulseRetry":
            guard !engine.chat.isReplying else {
                return Response(Error: T("Pulse 正在回答其他问题，请稍后再问", "Pulse is answering another question. Try again in a moment."))
            }
            if req.Action == "pulseRetry" {
                guard let message = engine.chat.messages.first(where: { $0.id == req.ID && $0.problem != nil && $0.about == nil }) else {
                    return Response(Error: T("这条消息已变化，请刷新", "This message changed. Refresh."))
                }
                engine.retryMasterMessage(message)
            } else {
                guard req.Text.utf8.count <= 16_000 else { return Response(Error: T("问题过长", "The question is too long")) }
                guard engine.sendMasterMessage(req.Text) else { return Response(Error: T("请先写下问题", "Write a question first")) }
            }
        default: return nil
        }
        return Response(Pulse: talk(engine, full: true, withNews: req.Option == "news"))
    }
}
