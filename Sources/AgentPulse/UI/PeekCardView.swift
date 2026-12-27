import SwiftUI

struct PeekCardView: View {
    let item: MasterAttentionItem
    let sessionName: String
    let others: Int
    let hasNotch: Bool
    let animated: Bool
    let onPeekAction: (PeekAction, MasterAttentionItem) -> Void
    let onVoiceSetup: () -> Void

    @ObservedObject private var voice = VoiceInputController.shared
    @State private var peekReplyText: String = ""
    /// Option currently hovered in the peek card; swaps the evidence box to preview its action.
    @State private var hoveredPeekOptionID: String? = nil
    /// While the reply field has focus, Return sends the reply instead of the default option.
    @FocusState private var peekReplyFocused: Bool

    var body: some View {
        peekCard(item)
            .onChange(of: item.id) { oldID, _ in
                hoveredPeekOptionID = nil
                // Keep the draft when Master replaces the provisional card in place.
                if item.supersedesID != oldID { peekReplyText = "" }
            }
    }

    private func peekCard(_ item: MasterAttentionItem) -> some View {
        let actionOpts = item.peekActionOptions
        let firstRecID = actionOpts.first(where: \.isRecommended)?.id
        let shortcutsEnabled = !peekReplyFocused && peekReplyText.isEmpty && !voice.isActive(item.voiceTarget)
        let hoveredOption = hoveredPeekOptionID.flatMap { id in actionOpts.first(where: { $0.id == id }) }

        return VStack(alignment: .leading, spacing: PeekLayout.sectionSpacing) {
            HStack(spacing: Space.m) {
                attentionAvatar(item)

                VStack(alignment: .leading, spacing: Space.xs) {
                    HStack(spacing: Space.xs) {
                        ActivityPill(label: item.badge.label, color: item.badge.severity.color,
                                     highlighted: item.liveGateActive)
                        Text(peekTitle(item))
                            .type(.micro, .semibold)
                            .foregroundColor(Nocturne.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if item.liveGateActive {
                            Text(T("实时", "Live"))
                                .type(.micro, .bold)
                                .foregroundColor(Nocturne.settled)
                                .fixedSize()
                        }
                    }

                    Text(MarkdownInlineRenderer.attributedString(
                        actionOpts.isEmpty ? peekSubtitle(item) : item.reason,
                        fontSize: TypeSize.small.rawValue,
                        weight: .semibold,
                        baseColor: Nocturne.title,
                        allowLinks: false
                    ))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: Space.s)

                if item.isAwaitingMaster {
                    // Popped before the Master answered; its options replace this card in place.
                    HStack(spacing: Space.xs) {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.55)
                            .frame(width: ControlSize.mark, height: ControlSize.mark)
                        Text(T("Pulse 正在读…", "Pulse is reading…"))
                            .type(.caption, .semibold)
                            .foregroundColor(Nocturne.secondary)
                    }
                    .pill(.raised)
                }

                if others > 0 {
                    Text(item.isAwaitingMaster ? "+\(others)" : T("还有 \(others) 项", "\(others) more"))
                        .type(.caption, .medium)
                        .foregroundColor(Nocturne.faint)
                        .pill(.raised)
                }

                // Manual close button. `IslandPeekCoordinator` also folds an untouched peek.
                Button {
                    onPeekAction(.close, item)
                } label: {
                    Image(systemName: "xmark")
                        .type(.micro, .bold)
                        .foregroundColor(Nocturne.secondary)
                        .disc(.raised)
                }
                .buttonStyle(Pressable())
                .help(T("关闭", "Close"))
                .accessibilityLabel(Text(T("关闭", "Close")))
            }
            .frame(height: PeekLayout.headerHeight)

            ScrollView(.vertical) {
                MarkdownMessageView(
                    text: hoveredOption.map { item.actionPreview(for: $0) } ?? item.evidence.map(PeekReadingDocument.shownEvidence) ?? T("仅有状态摘要 · 未收到原文", "Status only. The original text did not arrive."),
                    fontSize: TypeSize.micro.rawValue,
                    textColor: hoveredOption != nil ? Nocturne.title : Nocturne.secondary,
                    boldColor: Nocturne.title,
                    compact: true,
                    expandsWidth: true
                )
            }
            .textSelection(.enabled)
            .id("\(item.id):\(hoveredOption?.id ?? "evidence")")
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: item.excerptHeight)
            .surface(hoveredOption == nil ? .facts : .option(pick: true), inset: MasterAttentionItem.evidenceInset)
            .help(item.evidenceOrigin ?? T("会话原文", "Original text"))
            .animation(.easeOut(duration: 0.12), value: hoveredPeekOptionID)

            if let advice = item.masterAdvice {
                HStack(spacing: Space.s) {
                    PulseOrbView(mode: .idle, tone: .brand, size: ControlSize.icon, animated: false)
                    Text(T("Pulse 建议", "Pulse"))
                        .type(.caption, .semibold)
                        .foregroundColor(Nocturne.warm)
                        .fixedSize()
                    Text(MarkdownInlineRenderer.attributedString(advice, fontSize: TypeSize.caption.rawValue,
                        baseColor: Nocturne.body, boldColor: Nocturne.title, allowLinks: false))
                        .lineLimit(2)
                        .help(advice)
                }
                .frame(height: PeekLayout.adviceHeight)
            }

            if !actionOpts.isEmpty {
                VStack(spacing: PeekLayout.buttonSpacing) {
                    ForEach(actionOpts) { option in
                        Button {
                            onPeekAction(.executeOption(option), item)
                        } label: {
                            AnswerRow(title: option.displayAction, detail: option.supportingText(fallback: item.recommendation ?? item.reason),
                                      pick: option.isRecommended, hovered: hoveredPeekOptionID == option.id,
                                      effect: option.effectLabel(live: item.canDirectReply), compact: true)
                                .accessibilityElement(children: .combine)
                                .accessibilityHint(option.isRecommended ? Text(T("Pulse 建议", "Suggested by Pulse")) : Text(""))
                        }
                        .buttonStyle(Pressable(wide: true))
                        .accessibilityIdentifier("native.card.\(option.id)")
                        .keyboardShortcut((option.id == firstRecID && shortcutsEnabled) ? .defaultAction : nil)
                        .onHover { hovering in
                            if hovering {
                                hoveredPeekOptionID = option.id
                            } else if hoveredPeekOptionID == option.id {
                                hoveredPeekOptionID = nil
                            }
                        }
                        .help(item.explanation(for: option))
                    }
                }
            }

            HStack(spacing: Space.s) {
                if item.acceptsReply {
                    peekReplyField(item)
                } else {
                    Spacer()
                }
                PillButton(title: T("不处理", "Leave it"), tint: Nocturne.secondary) { onPeekAction(.dismiss, item) }
                    .help(T("关闭这项，会话不会收到消息", "Close this. Nothing is sent to the conversation."))
                    .accessibilityIdentifier("native.card.ignore")
                    .fixedSize()
                PillButton(title: T("打开窗口", "Open window"), icon: "arrow.up.forward") { onPeekAction(.open, item) }
                    .keyboardShortcut((actionOpts.isEmpty && shortcutsEnabled) ? .defaultAction : nil)
                    .help(T("跳到对应终端或 IDE 窗口，这项算处理过", "Open its terminal or IDE window. This counts as handled."))
                    .fixedSize()
            }
            .frame(height: PeekLayout.footerHeight)
        }
        .padding(.horizontal, PeekLayout.hPad)
        .padding(.top, hasNotch ? PeekLayout.topPadNotch : PeekLayout.topPadFloating)
        .padding(.bottom, PeekLayout.bottomPad)
        .frame(maxWidth: .infinity, alignment: .leading)
        .container(radius: Radius.xxl, inset: PeekLayout.hPad)
    }

    /// Free-form reply sent straight to the session, for when none of the options fit.
    private func peekReplyField(_ item: MasterAttentionItem) -> some View {
        let trimmed = peekReplyText.trimmingCharacters(in: .whitespacesAndNewlines)
        let send = {
            guard !trimmed.isEmpty, !voice.isActive(item.voiceTarget) else { return }
            peekReplyText = ""
            onPeekAction(.reply(trimmed), item)
        }
        return HStack(spacing: Space.xs) {
            VoiceInputButton(
                target: item.voiceTarget,
                text: $peekReplyText,
                showsLabel: true,
                size: ControlSize.small,
                onNeedsSetup: { onVoiceSetup() },
                onInserted: { peekReplyFocused = true }
            )
            .id(item.voiceTarget)
            TextField(T("或输入文字", "or type"), text: $peekReplyText)
                .accessibilityIdentifier("native.card.input")
                .focused($peekReplyFocused)
                .textFieldStyle(.plain)
                .type(.micro)
                .foregroundColor(Nocturne.title)
                .onSubmit(send)
            if !trimmed.isEmpty {
                Button(action: send) {
                    Image(systemName: "paperplane.fill")
                        .type(.micro)
                        .foregroundColor(Nocturne.pickTitle)
                        .disc(.option(pick: true), size: ControlSize.small)
                }
                .buttonStyle(Pressable())
                .accessibilityIdentifier("native.card.send")
                .disabled(voice.isActive(item.voiceTarget))
                .help(item.canDirectReply || item.isAwaitingMaster ? T("发送给该会话", "Send to this session") : T("复制并打开原窗口", "Copy and open the window"))
            }
        }
        .frame(maxWidth: .infinity)
        .pill(.field(focused: peekReplyFocused), height: PeekLayout.footerHeight, inset: Space.xs)
    }

    private func attentionAvatar(_ item: MasterAttentionItem) -> some View {
        ZStack(alignment: .bottomTrailing) {
            PulseOrbView(
                mode: .from(severity: item.badge.severity),
                size: ControlSize.regular,
                animated: animated
            )
            if let agent = item.agent {
                Circle()
                    .fill(Nocturne.hardware)
                    .frame(width: ControlSize.small, height: ControlSize.small)
                    .overlay(AgentIcon(agent.mark, size: ControlSize.mark))
                    .offset(x: Space.xs, y: Space.xs)
            }
        }
    }

    private func peekTitle(_ item: MasterAttentionItem) -> String {
        if item.severity == .conflict {
            return item.projectName
        }
        let name = sessionName
        if let agent = item.agent {
            return "\(name) · \(agent.displayName)"
        }
        return name
    }

    private func peekSubtitle(_ item: MasterAttentionItem) -> String {
        let detail = item.reason.trimmingCharacters(in: .whitespacesAndNewlines)
        return detail.isEmpty ? sessionName : detail
    }
}
