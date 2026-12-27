import AppKit
import SwiftUI

// MARK: - Reading Document Model

/// Structured full-body reading representation derived from a `MasterAttentionItem`.
struct PeekReadingDocument: Equatable {
    let badge: String
    let errorExcerpt: String?
    let body: String
    let advice: String?
    let origin: String?
    let isFromTranscript: Bool

    var copyableText: String {
        if let errorExcerpt, !errorExcerpt.isEmpty {
            return body.isEmpty ? errorExcerpt : "\(errorExcerpt)\n\n\(body)"
        }
        return body
    }

    var characterCount: Int {
        copyableText.reduce(0) { count, ch in
            ch.isWhitespace ? count : count + 1
        }
    }

    static func resolve(
        item: MasterAttentionItem,
        transcriptReader: TranscriptTailReader = TranscriptTailReader()
    ) -> PeekReadingDocument {
        resolve(
            evidence: item.evidence,
            origin: item.evidenceOrigin,
            advice: item.masterAdvice,
            recommendation: item.recommendation,
            reason: item.reason,
            transcriptPath: item.transcriptPath,
            transcriptReader: transcriptReader
        )
    }

    static func resolve(
        card: MasterDecisionCard,
        evidence: String? = nil,
        origin: String? = nil,
        transcriptPath: String? = nil,
        transcriptReader: TranscriptTailReader = TranscriptTailReader()
    ) -> PeekReadingDocument {
        let effectiveEvidence = evidence ?? card.sourceExcerpt
        let effectiveTranscript = transcriptPath ?? card.transcriptPath
        return resolve(
            evidence: effectiveEvidence,
            origin: origin,
            advice: card.state == .pending ? card.detail : nil,
            recommendation: card.detail,
            reason: card.headline,
            transcriptPath: effectiveTranscript,
            transcriptReader: transcriptReader
        )
    }

    static func resolve(
        session: AgentSession,
        transcriptReader: TranscriptTailReader = TranscriptTailReader()
    ) -> PeekReadingDocument {
        let rawEvidence: String? = {
            if session.status == .error, let err = session.errorMessage, !err.isEmpty {
                return TriageEngine.formatExcerpt(label: "错误片段", text: err)
            }
            if session.status == .waiting, let q = session.questionExcerpt, !q.isEmpty {
                return TriageEngine.formatExcerpt(label: "原生提问", text: q)
            }
            if session.status == .waiting, let detail = session.toolDetail, !detail.isEmpty {
                return TriageEngine.formatExcerpt(label: "工具参数摘录", text: detail)
            }
            return nil
        }()
        return resolve(
            evidence: rawEvidence,
            origin: session.hostApp.map { T("实时会话 · \($0)", "Live session · \($0)") },
            advice: nil,
            recommendation: session.liveActivityText ?? session.summary,
            reason: session.displaySubtitle,
            transcriptPath: session.transcriptPath,
            transcriptReader: transcriptReader
        )
    }

    /// The stored passage with its source names in the interface language. The passage itself is never touched.
    static func shownEvidence(_ raw: String) -> String {
        let names = ["回复原文片段", "会话记录摘录", "工具参数摘录", "原生提问", "错误片段"]
        return raw.components(separatedBy: "\n").map { line in
            names.contains { line == $0 || line.hasPrefix($0 + " · ") } ? StateName.shown(line) : line
        }.joined(separator: "\n")
    }

    /// Clean inline preview text for Master feed cards (strips synthetic excerpt labels like `回复原文片段`).
    static func inlineExcerpt(from raw: String?) -> String? {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty, trimmed != "未收到事件原文" else { return nil }
        let parsed = splitEvidenceSections(trimmed)
        if let err = parsed.errorExcerpt, !err.isEmpty {
            return parsed.body.isEmpty ? err : "\(err)\n\(parsed.body)"
        }
        return parsed.body.isEmpty ? nil : parsed.body
    }

    static func resolve(
        evidence: String?,
        origin: String?,
        advice: String?,
        recommendation: String?,
        reason: String,
        transcriptPath: String?,
        transcriptReader: TranscriptTailReader = TranscriptTailReader()
    ) -> PeekReadingDocument {
        let rawEvidence = evidence?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let needsTranscript = rawEvidence.isEmpty
            || rawEvidence == "未收到事件原文"
            || rawEvidence.hasSuffix("…")
        let transcriptText: String? = {
            guard needsTranscript,
                  let path = transcriptPath,
                  !path.isEmpty else {
                return nil
            }
            return transcriptReader.readLatestAssistantMessage(path: path)
        }()
        return parse(
            evidence: evidence,
            origin: origin,
            advice: advice,
            recommendation: recommendation,
            reason: reason,
            fullTranscriptMessage: transcriptText
        )
    }

    static func parse(item: MasterAttentionItem, fullTranscriptMessage: String?) -> PeekReadingDocument {
        parse(
            evidence: item.evidence,
            origin: item.evidenceOrigin,
            advice: item.masterAdvice,
            recommendation: item.recommendation,
            reason: item.reason,
            fullTranscriptMessage: fullTranscriptMessage
        )
    }

    static func parse(
        evidence: String?,
        origin: String?,
        advice explicitAdvice: String?,
        recommendation: String?,
        reason: String,
        fullTranscriptMessage: String?
    ) -> PeekReadingDocument {
        let rawEvidence = evidence?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let normalizedTranscript = fullTranscriptMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validTranscript = (normalizedTranscript?.isEmpty == false) ? normalizedTranscript : nil

        var badge = "回复正文"
        var errorExcerpt: String? = nil
        var body = ""
        var isFromTranscript = false

        if !rawEvidence.isEmpty && rawEvidence != "未收到事件原文" {
            let parsed = splitEvidenceSections(rawEvidence)
            badge = parsed.badge
            errorExcerpt = parsed.errorExcerpt
            body = parsed.body
        }

        // Upgrade clipped excerpts (`…`) when the transcript's latest assistant message matches the prefix.
        if body.hasSuffix("…"), let full = validTranscript, full.count > body.count {
            let clippedPrefix = String(body.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            let checkPrefix = String(clippedPrefix.prefix(48))
            if !checkPrefix.isEmpty && full.hasPrefix(checkPrefix) {
                body = full
                isFromTranscript = true
            }
        }

        // Fallback when no raw evidence was attached (e.g. waiting session or restored card).
        if body.isEmpty && errorExcerpt == nil {
            if let full = validTranscript {
                badge = "最近回复"
                body = full
                isFromTranscript = true
            } else if let rec = recommendation?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rec.isEmpty {
                badge = "详情"
                body = rec
            } else {
                let fallbackReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
                badge = "摘要"
                body = fallbackReason.isEmpty ? "暂无更多正文内容" : fallbackReason
            }
        }

        let advice: String? = {
            if let explicit = explicitAdvice?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicit.isEmpty,
               explicit != body {
                return explicit
            }
            if let rec = recommendation?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rec.isEmpty,
               rec != body,
               rec != reason.trimmingCharacters(in: .whitespacesAndNewlines) {
                return rec
            }
            return nil
        }()

        return PeekReadingDocument(
            badge: badge,
            errorExcerpt: errorExcerpt,
            body: body,
            advice: advice,
            origin: origin,
            isFromTranscript: isFromTranscript
        )
    }

    private struct ParsedEvidence {
        let badge: String
        let errorExcerpt: String?
        let body: String
    }

    private static func splitEvidenceSections(_ raw: String) -> ParsedEvidence {
        let knownLabels: [(prefix: String, badge: String)] = [
            ("回复原文片段", "回复正文"),
            ("会话记录摘录", "会话记录"),
            ("工具参数摘录", "工具参数"),
            ("原生提问", "原生提问"),
            ("错误片段", "错误详情"),
            ("Master 直接回复请求 · 本地审批模板", "审批详情"),
            ("Master 策略变更请求 · 本地审批模板", "审批详情")
        ]

        // Combined `错误片段` + `回复原文片段` / `会话记录摘录` from `TriageEngine.evaluate`.
        if raw.hasPrefix("错误片段") {
            let replyMarkers = ["\n回复原文片段\n", "\n回复原文片段 · ", "\n会话记录摘录\n", "\n会话记录摘录 · "]
            for marker in replyMarkers {
                if let range = raw.range(of: marker) {
                    let errorPart = stripLabel("错误片段", from: String(raw[..<range.lowerBound]))
                    let replyRaw = String(raw[range.lowerBound...]).trimmingCharacters(in: .newlines)
                    let replyLabel = marker.contains("会话记录摘录") ? "会话记录摘录" : "回复原文片段"
                    let replyPart = stripLabel(replyLabel, from: replyRaw)
                    return ParsedEvidence(
                        badge: "错误与回复",
                        errorExcerpt: errorPart.isEmpty ? nil : errorPart,
                        body: replyPart
                    )
                }
            }
        }

        for entry in knownLabels {
            if raw.hasPrefix(entry.prefix) {
                let stripped = stripLabel(entry.prefix, from: raw)
                if !stripped.isEmpty {
                    return ParsedEvidence(badge: entry.badge, errorExcerpt: nil, body: stripped)
                }
            }
        }

        return ParsedEvidence(badge: "回复正文", errorExcerpt: nil, body: raw)
    }

    private static func stripLabel(_ label: String, from text: String) -> String {
        guard text.hasPrefix(label) else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var rest = text.dropFirst(label.count)
        if rest.hasPrefix(" · ") {
            rest = rest.dropFirst(3)
        } else if rest.hasPrefix("\n") {
            rest = rest.dropFirst(1)
        }
        return String(rest).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Side-by-Side Geometry

enum PeekReadingLayout {
    enum Placement: Equatable {
        case right
        case left
        case below
    }

    struct Result: Equatable {
        let frame: NSRect
        let placement: Placement
    }

    static let gap: CGFloat = 10
    static let screenMargin: CGFloat = 16
    static let idealWidth: CGFloat = 580
    static let minSideWidth: CGFloat = 360
    static let minHeight: CGFloat = 300
    static let maxHeight: CGFloat = 760

    static func computeFrame(
        for document: PeekReadingDocument,
        headline: String,
        peekFrame: NSRect,
        visibleFrame: NSRect,
        topInset: CGFloat
    ) -> Result {
        let rightSpace = visibleFrame.maxX - peekFrame.maxX - gap - screenMargin
        let leftSpace = peekFrame.minX - visibleFrame.minX - gap - screenMargin

        let placement: Placement
        let width: CGFloat
        if rightSpace >= minSideWidth && (rightSpace >= idealWidth || rightSpace >= leftSpace - 40) {
            placement = .right
            width = floor(min(idealWidth, rightSpace))
        } else if leftSpace >= minSideWidth {
            placement = .left
            width = floor(min(idealWidth, leftSpace))
        } else {
            placement = .below
            width = floor(min(idealWidth, max(320, visibleFrame.width - screenMargin * 2)))
        }

        let estimated = estimatedHeight(for: document, headline: headline, width: width)

        switch placement {
        case .right, .left:
            let topY = min(visibleFrame.maxY - 8, peekFrame.maxY - topInset - 8)
            let availableHeight = max(220, topY - (visibleFrame.minY + screenMargin))
            let cappedMax = min(maxHeight, availableHeight)
            let cappedMin = min(minHeight, cappedMax)
            let height = ceil(min(cappedMax, max(cappedMin, estimated)))
            let rawX = (placement == .right) ? (peekFrame.maxX + gap) : (peekFrame.minX - gap - width)
            let clampedX = min(max(rawX, visibleFrame.minX + screenMargin), visibleFrame.maxX - screenMargin - width)
            let clampedY = max(visibleFrame.minY + screenMargin, topY - height)
            return Result(
                frame: NSRect(x: round(clampedX), y: round(clampedY), width: width, height: height),
                placement: placement
            )

        case .below:
            let topY = peekFrame.minY - gap
            let availableHeight = max(200, topY - (visibleFrame.minY + screenMargin))
            let cappedMax = min(maxHeight, availableHeight)
            let cappedMin = min(minHeight, cappedMax)
            let height = ceil(min(cappedMax, max(cappedMin, estimated)))
            let rawX = peekFrame.midX - width / 2
            let clampedX = min(max(rawX, visibleFrame.minX + screenMargin), visibleFrame.maxX - screenMargin - width)
            let clampedY = max(visibleFrame.minY + screenMargin, topY - height)
            return Result(
                frame: NSRect(x: round(clampedX), y: round(clampedY), width: width, height: height),
                placement: .below
            )
        }
    }

    static func estimatedHeight(for document: PeekReadingDocument, headline: String, width: CGFloat) -> CGFloat {
        let contentWidth = max(220, width - 48)
        let charsPerLine = max(20, Int(contentWidth / 11.5))

        let headlineLines = min(2, max(1, Int(ceil(Double(max(1, headline.count)) / Double(max(18, charsPerLine - 4))))))
        let headerHeight: CGFloat = 56 + CGFloat(headlineLines) * 20
        let footerHeight: CGFloat = 34
        let bodyPadding: CGFloat = 44

        var bodyHeight: CGFloat = 0
        if let err = document.errorExcerpt, !err.isEmpty {
            bodyHeight += estimateMarkdownHeight(err, charsPerLine: charsPerLine - 4) + 46
        }
        bodyHeight += estimateMarkdownHeight(document.body, charsPerLine: charsPerLine)
        if let advice = document.advice, !advice.isEmpty {
            bodyHeight += estimateMarkdownHeight(advice, charsPerLine: charsPerLine - 4) + 52
        }

        return headerHeight + footerHeight + bodyPadding + bodyHeight
    }

    private static func estimateMarkdownHeight(_ text: String, charsPerLine: Int) -> CGFloat {
        let blocks = MarkdownBlockParser.parse(text)
        guard !blocks.isEmpty else { return 32 }

        var total: CGFloat = 0
        for (idx, block) in blocks.enumerated() {
            if idx > 0 { total += 12 }
            switch block {
            case let .heading(level, content):
                let lines = wrappedLineCount(content, charsPerLine: max(16, charsPerLine - 4))
                let lineH: CGFloat = level <= 2 ? 26 : 22
                total += CGFloat(lines) * lineH + (idx > 0 ? 8 : 0)
            case let .paragraph(content):
                let lines = wrappedLineCount(content, charsPerLine: charsPerLine)
                total += CGFloat(lines) * 22.5
            case let .codeBlock(_, code):
                let lineCount = max(1, code.split(separator: "\n", omittingEmptySubsequences: false).count)
                total += CGFloat(lineCount) * 18.5 + 48
            case let .list(items):
                for item in items {
                    let lines = wrappedLineCount(item.text, charsPerLine: max(16, charsPerLine - 4))
                    total += CGFloat(lines) * 21.5 + 6
                }
            case let .blockquote(content):
                let lines = wrappedLineCount(content, charsPerLine: max(16, charsPerLine - 4))
                total += CGFloat(lines) * 22 + 8
            case let .table(_, _, rows):
                total += CGFloat(rows.count + 1) * 32 + 16
            case .thematicBreak:
                total += 14
            }
        }
        return total
    }

    private static func wrappedLineCount(_ text: String, charsPerLine: Int) -> Int {
        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var count = 0
        for line in rawLines {
            if line.isEmpty {
                count += 1
            } else {
                // CJK characters are roughly ~1.5x wider than ASCII Latin glyphs.
                var weightedUnits: Double = 0
                for scalar in line.unicodeScalars {
                    weightedUnits += scalar.value > 0x2E7F ? 1.35 : 0.72
                }
                count += max(1, Int(ceil(weightedUnits / Double(charsPerLine))))
            }
        }
        return max(1, count)
    }
}

// MARK: - Hover-Tracking Hosting View & Reading Panel

/// `NSHostingView` subclass that accepts first click while inactive and installs an always-active
/// `NSTrackingArea` so hover enter/exit fires reliably even while AgentPulse is in the background.
final class HoverTrackingHostingView<Content: View>: NSHostingView<Content> {
    var onHoverChanged: ((Bool) -> Void)?
    private var hoverArea: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea {
            removeTrackingArea(hoverArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChanged?(false)
    }
}

/// Non-activating borderless floating reading panel that opens beside the peek popup on hover.
final class PeekReadingPanel: NSPanel {
    private var fadeGeneration: UInt64 = 0

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Route standard Edit shortcuts (`⌘C/A`) to `NSApp.mainMenu` even while `.nonactivatingPanel`.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) {
            return true
        }
        if event.type == .keyDown,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command),
           NSApp.mainMenu?.performKeyEquivalent(with: event) == true {
            return true
        }
        return false
    }

    func relinquishKeyWindow() {
        guard isKeyWindow else { return }
        if isVisible {
            orderOut(nil)
            orderFrontRegardless()
        } else {
            resignKey()
        }
    }

    func present(at target: NSRect, placement: PeekReadingLayout.Placement, animated: Bool) {
        fadeGeneration &+= 1
        let wasVisible = isVisible && alphaValue > 0.05

        if !animated {
            setFrame(target, display: true)
            alphaValue = 1
            if !isVisible { orderFrontRegardless() }
            return
        }

        if !wasVisible {
            let offsetX: CGFloat
            let offsetY: CGFloat
            switch placement {
            case .right: offsetX = -10; offsetY = 0
            case .left:  offsetX = 10;  offsetY = 0
            case .below: offsetX = 0;   offsetY = 10
            }
            var startFrame = target
            startFrame.origin.x += offsetX
            startFrame.origin.y += offsetY
            alphaValue = 0
            setFrame(startFrame, display: true)
            orderFrontRegardless()
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = wasVisible ? 0.18 : 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.animator().setFrame(target, display: true)
            self.animator().alphaValue = 1
        }
    }

    func dismiss(animated: Bool) {
        fadeGeneration &+= 1
        let gen = fadeGeneration
        guard isVisible else {
            alphaValue = 0
            return
        }
        if isKeyWindow {
            resignKey()
        }
        guard animated else {
            alphaValue = 0
            orderOut(nil)
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            self.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.fadeGeneration == gen else { return }
                self.orderOut(nil)
            }
        })
    }
}

// MARK: - Unified Reading Target (Peek Popup + Master Feed Cards)

/// Unified content payload rendered inside `PeekReadingView` for either a peek popup or a
/// hovered Master feed card / live activity row.
struct PeekReadingTarget: Equatable {
    let id: String
    let scrollKey: String
    let accentColor: Color
    let statusLabel: String
    let highlighted: Bool
    let sessionLabel: String
    let headline: String
    let isAwaitingMaster: Bool
    let document: PeekReadingDocument

    static func from(
        item: MasterAttentionItem,
        sessionName: String,
        transcriptReader: TranscriptTailReader = TranscriptTailReader()
    ) -> PeekReadingTarget {
        let label: String = {
            if item.severity == .conflict { return item.projectName }
            if let agent = item.agent { return "\(sessionName) · \(agent.displayName)" }
            return sessionName
        }()
        let headline: String = {
            let r = item.reason.trimmingCharacters(in: .whitespacesAndNewlines)
            if !r.isEmpty { return r }
            let t = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? sessionName : t
        }()
        return PeekReadingTarget(
            id: "peek:\(item.id)",
            scrollKey: "peek:\(item.supersedesID ?? item.id)",
            accentColor: item.badge.severity.color,
            statusLabel: item.badge.label,
            highlighted: item.liveGateActive,
            sessionLabel: label,
            headline: headline,
            isAwaitingMaster: item.isAwaitingMaster,
            document: PeekReadingDocument.resolve(item: item, transcriptReader: transcriptReader)
        )
    }

    static func from(
        card: MasterDecisionCard,
        sessionName: String,
        evidence: String? = nil,
        evidenceOrigin: String? = nil,
        transcriptPath: String? = nil,
        transcriptReader: TranscriptTailReader = TranscriptTailReader()
    ) -> PeekReadingTarget {
        let status: (label: String, color: Color, highlighted: Bool) = {
            switch card.state {
            case .pending:
                let isErr = card.eventKind == "error"
                return (isErr ? T("出错", "Error") : T("待确认", "Waiting"), isErr ? Nocturne.alert : Nocturne.caution, card.liveGateID != nil)
            case .autoHandled:
                return (T("自动处理", "Handled automatically"), Nocturne.settled, false)
            case .resolved:
                return (T("已处理", "Handled"), Nocturne.secondary, false)
            case .expired:
                return (T("已过时", "Expired"), Nocturne.faint, false)
            }
        }()
        let label = card.agent.map { "\(sessionName) · \($0.displayName)" } ?? sessionName
        let origin: String? = {
            if let evidenceOrigin, !evidenceOrigin.isEmpty { return evidenceOrigin }
            if let chosen = card.chosenOptionLabel.map(StateName.shown), !chosen.isEmpty { return T("已选择 · \(chosen)", "Chosen · \(chosen)") }
            return nil
        }()
        return PeekReadingTarget(
            id: "feed:\(card.id)",
            scrollKey: "feed:\(card.id)",
            accentColor: status.color,
            statusLabel: status.label,
            highlighted: status.highlighted,
            sessionLabel: label,
            headline: card.headline,
            isAwaitingMaster: false,
            document: PeekReadingDocument.resolve(
                card: card,
                evidence: evidence,
                origin: origin,
                transcriptPath: transcriptPath,
                transcriptReader: transcriptReader
            )
        )
    }

    static func from(
        session: AgentSession,
        sessionName: String,
        transcriptReader: TranscriptTailReader = TranscriptTailReader()
    ) -> PeekReadingTarget {
        let label = "\(sessionName) · \(session.agent.displayName)"
        return PeekReadingTarget(
            id: "session:\(session.id)",
            scrollKey: "session:\(session.id)",
            accentColor: session.status.color,
            statusLabel: session.status.displayLabel,
            highlighted: session.status.isActive || session.status == .waiting,
            sessionLabel: label,
            headline: session.displaySubtitle,
            isAwaitingMaster: false,
            document: PeekReadingDocument.resolve(session: session, transcriptReader: transcriptReader)
        )
    }
}

// MARK: - Editorial Reading View

struct PeekReadingView: View {
    @ObservedObject var presenter: IslandPresenter
    let onClose: () -> Void
    var onDidCopyAll: () -> Void = {}

    @State private var didCopy = false

    private static let surfaceBg = Nocturne.field
    private static let bodyTextColor = Nocturne.body
    private static let bodyBoldColor = Nocturne.title
    static let cornerRadius = Radius.xl
    static let inset = Space.l

    var body: some View {
        Group {
            if let target = presenter.readingTarget {
                readingCard(target: target)
            } else {
                Color.clear
            }
        }
        .preferredColorScheme(.dark)
    }

    private func readingCard(target: PeekReadingTarget) -> some View {
        let document = target.document

        return VStack(alignment: .leading, spacing: 0) {
            header(target: target)

            Rectangle()
                .fill(Nocturne.cardHover)
                .frame(height: Stroke.hair)

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: Space.l) {
                    if let errorExcerpt = document.errorExcerpt, !errorExcerpt.isEmpty {
                        errorCallout(errorExcerpt)
                    }

                    if !document.body.isEmpty {
                        MarkdownMessageView(
                            text: document.body,
                            fontSize: TypeSize.body.rawValue,
                            textColor: Self.bodyTextColor,
                            boldColor: Self.bodyBoldColor,
                            compact: false,
                            readingMode: true,
                            expandsWidth: true
                        )
                    }

                    if let advice = document.advice, !advice.isEmpty {
                        adviceCallout(advice)
                    }
                }
                .padding(Self.inset)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(target.scrollKey)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle()
                .fill(Nocturne.cardHover)
                .frame(height: Stroke.hair)

            footer(document: document)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .fill(Self.surfaceBg.opacity(0.97))
        }
        .overlay(alignment: .top) {
            LinearGradient(
                colors: [target.accentColor.opacity(0.32), target.accentColor.opacity(0.06), .clear],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(height: Stroke.accent)
            .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .strokeBorder(Nocturne.raised, lineWidth: 0.8)
                .allowsHitTesting(false)
        )
        .container(radius: Self.cornerRadius, inset: Self.inset)
        .onChange(of: target.id) { _, _ in
            didCopy = false
        }
    }

    private func header(target: PeekReadingTarget) -> some View {
        let document = target.document
        return HStack(alignment: .top, spacing: Space.m) {
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack(spacing: Space.s) {
                    ActivityPill(label: target.statusLabel, color: target.accentColor, highlighted: target.highlighted)

                    Text(target.sessionLabel)
                        .type(.caption, .semibold)
                        .foregroundColor(Nocturne.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text(StateName.shown(document.badge))
                        .type(.micro, .medium)
                        .foregroundColor(Nocturne.faint)
                        .pill(.raised, height: ControlSize.small)
                        .fixedSize()

                    if target.isAwaitingMaster {
                        HStack(spacing: Space.xs) {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.5)
                                .frame(width: ControlSize.dot, height: ControlSize.dot)
                            Text(T("Pulse 正在读…", "Pulse is reading…"))
                                .type(.micro, .medium)
                                .foregroundColor(Nocturne.faint)
                        }
                        .fixedSize()
                    }
                }

                Text(MarkdownInlineRenderer.attributedString(
                    target.headline,
                    fontSize: TypeSize.body.rawValue,
                    weight: .semibold,
                    baseColor: Nocturne.title,
                    boldColor: Nocturne.title,
                    allowLinks: false
                ))
                .lineSpacing(Space.xs)
                .lineLimit(2)
                .truncationMode(.tail)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: Space.s)

            HStack(spacing: Space.xs) {
                PillButton(title: didCopy ? T("已复制", "Copied") : T("复制", "Copy"), icon: didCopy ? "checkmark" : "doc.on.doc",
                           tint: didCopy ? Nocturne.settled : Nocturne.secondary) { copyAll(document.copyableText) }
                    .help(T("复制全文", "Copy all"))
                RoundButton(icon: "xmark", label: T("关闭正文窗口 (Esc)", "Close (Esc)"), size: ControlSize.compact, action: onClose)
            }
            .fixedSize()
        }
        .padding(Self.inset)
    }

    private func errorCallout(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.xs) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .type(.caption, .semibold)
                    .foregroundColor(Nocturne.alert)
                Text(T("报错信息", "Error"))
                    .type(.caption, .semibold)
                    .foregroundColor(Nocturne.alert)
            }
            MarkdownMessageView(
                text: text,
                fontSize: TypeSize.small.rawValue,
                textColor: Nocturne.title,
                boldColor: Nocturne.title,
                compact: false,
                readingMode: true,
                expandsWidth: true
            )
        }
                .frame(maxWidth: .infinity, alignment: .leading)
        .surface(.tinted(Nocturne.alert))

    }

    private func adviceCallout(_ advice: String) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.xs) {
                Image(systemName: "sparkle")
                    .type(.caption, .semibold)
                    .foregroundColor(Nocturne.warm)
                Text(T("Pulse 建议", "Pulse"))
                    .type(.caption, .semibold)
                    .foregroundColor(Nocturne.warm)
            }
            MarkdownMessageView(
                text: advice,
                fontSize: TypeSize.small.rawValue,
                textColor: Nocturne.title,
                boldColor: Nocturne.title,
                compact: false,
                readingMode: true,
                expandsWidth: true
            )
        }
                .frame(maxWidth: .infinity, alignment: .leading)
        .surface(.tinted(Nocturne.warm))

    }

    private func footer(document: PeekReadingDocument) -> some View {
        HStack(spacing: Space.s) {
            if let origin = document.origin, !origin.isEmpty {
                Text(origin)
                    .type(.caption)
                    .foregroundColor(Nocturne.faint)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else if document.isFromTranscript {
                Text(T("已从会话记录加载完整正文", "Full text loaded from the session log"))
                    .type(.caption)
                    .foregroundColor(Nocturne.faint)
            }

            Spacer(minLength: Space.s)

            Text(T("约 \(document.characterCount) 字 · ⌘C 复制选中", "About \(document.characterCount) characters · ⌘C copies the selection"))
                .type(.caption)
                .foregroundColor(Nocturne.faint)
                .monospacedDigit()
                .fixedSize()
        }
        .padding(.horizontal, Self.inset)
        .padding(.vertical, Space.s)
    }

    private func copyAll(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        onDidCopyAll()
        didCopy = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            didCopy = false
        }
    }
}
