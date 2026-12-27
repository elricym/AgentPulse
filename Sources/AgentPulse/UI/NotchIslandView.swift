import SwiftUI

enum IslandPhase: Equatable {
    case idle
    case peek
    case expanded
}

/// What the collapsed notch wings show. Blocking alerts win over live activity.
/// `label` is the one-line "what's happening now" (current tool, or the alert's project);
/// when present the wings widen to fit it.
enum CompactSignal: Equatable {
    case activity(running: Int, agent: AgentKind?, agents: [AgentKind] = [], label: String?)
    case alert(severity: AttentionSeverity, count: Int, agent: AgentKind?, label: String?)

    var label: String? {
        switch self {
        case let .activity(_, _, _, label), let .alert(_, _, _, label): return label
        }
    }
}

enum IslandTab: String, CaseIterable, Identifiable {
    case focus
    case inbox
    case sessions

    var id: String { rawValue }

    var title: String {
        switch self {
        case .focus:    return T("决策", "Decisions")
        case .inbox:    return "Inbox"
        case .sessions: return T("会话", "Sessions")
        }
    }
}

struct NotchMetrics: Equatable {
    /// Draw the island as a notch flush with the top edge. True on every screen: hardware-notch
    /// screens use the real cutout, others get a virtual notch sized to the menu bar.
    let drawsNotch: Bool
    let notchWidth: CGFloat
    let notchHeight: CGFloat
    /// The notch is drawn by us rather than covering a hardware cutout.
    var isVirtual: Bool = false

    static let fallback = NotchMetrics(drawsNotch: true, notchWidth: 160, notchHeight: 24, isVirtual: true)
}

enum PeekLayout {
    static let topPadNotch = Space.s
    static let topPadFloating = Space.m
    static let bottomPad = Space.l
    static let hPad = Space.l
    static let sectionSpacing = Space.s
    static let headerHeight = Space.unit * 10
    static let footerHeight = ControlSize.medium
    static let adviceHeight = ControlSize.regular
    static let buttonSpacing = Space.s
    static let buttonCornerRadius = Corner(radius: Radius.xxl, inset: hPad).inner

    static func contentHeight(for item: MasterAttentionItem?) -> CGFloat {
        let count = item?.peekActionOptions.count ?? 0
        let actions = count == 0 ? 0 : sectionSpacing + CGFloat(count) * AnswerRow.compactHeight
            + CGFloat(count - 1) * buttonSpacing
        let advice = item?.masterAdvice == nil ? 0 : adviceHeight + sectionSpacing
        return headerHeight + (item?.evidenceHeight ?? 0) + footerHeight + sectionSpacing * 2 + actions + advice
    }

    static let widthNotch = IslandSize.popupBesideNotch
    static let widthFloating = IslandSize.popupFloating
}

enum FeedReadingSource: Equatable {
    case card(MasterDecisionCard)
    case session(AgentSession)

    var targetID: String {
        switch self {
        case .card(let card):       return "feed:\(card.id)"
        case .session(let session): return "session:\(session.id)"
        }
    }
}

@MainActor
final class IslandPresenter: ObservableObject {
    @Published var phase: IslandPhase = .idle
    @Published var selectedTab: IslandTab = .focus
    /// Open on the queue whenever something waits, unless the user has moved to another view.
    var prefersFocus = true
    @Published var metrics: NotchMetrics = .fallback
    @Published var compact: CompactSignal = .activity(running: 0, agent: nil, label: nil)
    @Published var isHovering: Bool = false
    @Published var isHoveringReader: Bool = false

    @Published var peekItem: MasterAttentionItem? = nil
    @Published var hoveredFeedSource: FeedReadingSource? = nil
    @Published var readingTarget: PeekReadingTarget? = nil

    @Published var quietMode: Bool {
        didSet { UserDefaults.standard.set(quietMode, forKey: "agentpulse.island.quiet") }
    }
    @Published var showLiveActivity: Bool {
        didSet { UserDefaults.standard.set(showLiveActivity, forKey: "agentpulse.island.activity") }
    }
    @Published var displayChoice: IslandDisplayChoice {
        didSet { UserDefaults.standard.set(displayChoice.storage, forKey: "agentpulse.island.display") }
    }
    /// Display the island is currently placed on (0 when hidden or unknown).
    @Published var activeDisplayID: CGDirectDisplayID = 0

    init() {
        let defaults = UserDefaults.standard
        quietMode = defaults.bool(forKey: "agentpulse.island.quiet")
        showLiveActivity = defaults.object(forKey: "agentpulse.island.activity") as? Bool ?? true
        displayChoice = IslandDisplayChoice(storage: defaults.string(forKey: "agentpulse.island.display"))
    }

    var topInset: CGFloat {
        metrics.drawsNotch ? metrics.notchHeight : 0
    }

    var surfaceTopOffset: CGFloat {
        metrics.drawsNotch ? 0 : Space.s
    }

    var surfaceSize: CGSize {
        switch phase {
        case .idle:
            if metrics.drawsNotch {
                let h = metrics.notchHeight
                // Hardware notch: the label lives inside the cutout's footprint, so the wings stay narrow.
                if compact.label != nil, metrics.isVirtual {
                    return CGSize(width: metrics.notchWidth + 2 * IslandSize.labelWing, height: h)
                }
                switch compact {
                case .alert:
                    return CGSize(width: metrics.notchWidth + 2 * IslandSize.alertWing, height: h)
                case .activity:
                    return CGSize(width: metrics.notchWidth + 2 * IslandSize.activityWing, height: h)
                }
            } else {
                if compact.label != nil { return IslandSize.pillLabel }
                switch compact {
                case .alert:    return IslandSize.pillAlert
                case .activity: return IslandSize.pillActivity
                }
            }
        case .peek:
            let topPad = metrics.drawsNotch ? PeekLayout.topPadNotch : PeekLayout.topPadFloating
            let bodyH = topPad + PeekLayout.bottomPad + PeekLayout.contentHeight(for: peekItem)
            let width = metrics.drawsNotch ? PeekLayout.widthNotch : PeekLayout.widthFloating
            return CGSize(width: width, height: topInset + bodyH)
        case .expanded:
            return CGSize(width: IslandSize.page.width, height: min(IslandSize.tallest, topInset + IslandSize.page.height))
        }
    }
}

private struct BlurAmount: ViewModifier {
    let radius: CGFloat
    func body(content: Content) -> some View {
        content.blur(radius: radius)
    }
}

extension AnyTransition {
    static var islandContent: AnyTransition {
        .asymmetric(
            insertion: .opacity
                .combined(with: .scale(scale: 0.96, anchor: .top))
                .combined(with: .modifier(active: BlurAmount(radius: Space.s), identity: BlurAmount(radius: 0)))
                .animation(.easeOut(duration: 0.26).delay(0.08)),
            removal: .opacity.animation(.easeIn(duration: 0.10))
        )
    }
}

struct NotchIslandView: View {
    @ObservedObject var presenter: IslandPresenter
    @ObservedObject var store: StateStore
    @ObservedObject var engine: WorkstreamEngine
    let desk: FocusDesk
    let onExpand: () -> Void
    let onCollapse: () -> Void
    let onPeekAction: (PeekAction, MasterAttentionItem) -> Void
    let onOpenSettings: (SettingsSection?) -> Void
    let onOpenNativeSessions: (NativeSessionTarget) -> Void
    let onOpenMobileLink: () -> Void
    let onQuit: () -> Void

    @State private var masterInput: String = ""
    @State private var showAutonomyDrawer: Bool = false
    @State private var replyingCardID: String? = nil
    @State private var inlineReplyText: String = ""
    /// Master tab entries whose folded same-session history is expanded.
    @State private var expandedMergeIDs: Set<String> = []
    @Namespace private var tabNamespace

    private let hPad = Space.l

    private var hasNotch: Bool { presenter.metrics.drawsNotch }

    private var topRadius: CGFloat {
        guard hasNotch else { return 0 }
        switch presenter.phase {
        case .idle:     return NotchEdge.ear
        case .peek:     return Radius.m
        case .expanded: return Radius.l
        }
    }

    private var bottomRadius: CGFloat {
        switch presenter.phase {
        case .idle:     return hasNotch ? Radius.m : Radius.round(presenter.surfaceSize.height)
        case .peek:     return Radius.xxl
        case .expanded: return Radius.xxl
        }
    }

    var body: some View {
        GeometryReader { geometry in
            islandSurface(size: geometry.size)
        }
        .preferredColorScheme(.dark)
    }

    private func islandSurface(size: CGSize) -> some View {
        let shape = NotchShape(
            topCornerRadius: topRadius,
            bottomCornerRadius: bottomRadius,
            concaveTop: hasNotch
        )

        return ZStack(alignment: .top) {
            switch presenter.phase {
            case .idle:
                compactContent
                    .transition(.opacity.animation(.easeOut(duration: 0.18)))
            case .peek:
                peekContent
                    .padding(.horizontal, hasNotch ? topRadius : 0)
                    .transition(.islandContent)
            case .expanded:
                expandedContent
                    .padding(.horizontal, hasNotch ? topRadius : 0)
                    .transition(.islandContent)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .top)
        .background(shape.fill(Nocturne.hardware))
        .overlay(
            shape.strokeBorder(hasNotch ? .clear : Nocturne.lineStrong, lineWidth: Stroke.hair)
        )
        .clipShape(shape)
        .contentShape(shape)
        .onHover { hovering in
            presenter.isHovering = hovering
        }
        .animation(Motion.morph, value: presenter.phase)
        .animation(Motion.morph, value: presenter.surfaceSize)
    }

    // MARK: - 1. Compact (collapsed notch wings / floating pill)

    private var compactContent: some View {
        Button(action: onExpand) {
            if hasNotch && !presenter.metrics.isVirtual {
                notchWings
            } else {
                // Virtual notch or floating pill: nothing hides the centre, so lay out one row.
                compactRow
            }
        }
        .buttonStyle(Pressable(wide: true))
        .help(T("悬停或点击展开 · ⌥Space", "Hover or click to open · ⌥Space"))
    }

    /// Hardware notch: orb left of the cutout, count right of it, label centred inside the
    /// cutout's footprint (hidden by the bezel on the built-in panel, visible in captures/mirroring).
    private var notchWings: some View {
        let metrics = presenter.metrics
        let wing = max(0, (presenter.surfaceSize.width - metrics.notchWidth) / 2)
        return HStack(spacing: 0) {
            compactIcons
                .frame(width: wing, alignment: .center)
            Group {
                if let label = presenter.compact.label {
                    compactLabelText(label)
                        .padding(.horizontal, Space.m)
                } else {
                    Color.clear
                }
            }
            .frame(width: metrics.notchWidth)
            compactCount
                .frame(width: wing, alignment: .center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }

    /// Single continuous row: [pixel icons] [label] [count].
    private var compactRow: some View {
        HStack(spacing: Space.s) {
            compactIcons
            if let label = presenter.compact.label {
                compactLabelText(label)
            }
            Spacer(minLength: 0)
            compactCount
        }
        .padding(.horizontal, hasNotch ? Space.l : Space.m)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var compactIcons: some View {
        switch presenter.compact {
        case let .alert(severity, _, _, _):
            PulseOrbView(
                mode: .from(severity: severity),
                size: ControlSize.small,
                animated: presenter.showLiveActivity
            )
        case let .activity(running, agent, agents, _):
            let workingTones: [NocturneRing.Tone] = {
                guard running > 0 else { return [.idle] }
                if !agents.isEmpty { return agents.map(NocturneRing.Tone.working(for:)) }
                if let agent { return [.working(for: agent)] }
                return [.working]
            }()
            PulseOrbView(
                mode: running > 0 ? .working : .idle,
                tones: workingTones,
                size: ControlSize.small,
                animated: presenter.showLiveActivity
            )
        }
    }

    private func compactLabelText(_ label: String) -> some View {
        Text(label)
            .type(.caption, .semibold)
            .foregroundColor(Nocturne.title)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    @ViewBuilder
    private var compactCount: some View {
        switch presenter.compact {
        case let .alert(severity, count, _, label):
            Text(label == nil && count <= 1 ? severity.compactLabel : "\(count)")
                .type(.caption, .bold, design: .rounded)
                .foregroundColor(severity.color)
                .monospacedDigit()
                .fixedSize()
        case let .activity(running, _, _, _):
            Text("\(running)")
                .type(.caption, .bold, design: .rounded)
                .foregroundColor(running > 0 ? Nocturne.title : Nocturne.faint)
                .monospacedDigit()
                .fixedSize()
        }
    }

    // MARK: - 2. Peek (1-click Direct Action Options)

    private var peekContent: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: presenter.topInset)
            if let item = presenter.peekItem {
                PeekCardView(item: item, sessionName: engine.sessionName(for: item),
                             others: engine.blockingAttention.filter { $0.id != item.id }.count,
                             hasNotch: hasNotch, animated: presenter.showLiveActivity,
                             onPeekAction: onPeekAction, onVoiceSetup: { onOpenSettings(.voice) })
            }
        }
    }

    // MARK: - 3. Expanded (Master Decision Feed & Command Center)

    private var statusLine: String {
        var parts: [String] = []
        let pending = engine.pendingCardCount
        if pending > 0 { parts.append(T("\(pending) 项待拍板", "\(pending) waiting")) }
        if store.activeCount > 0 { parts.append(T("\(store.activeCount) 个运行中", "\(store.activeCount) running")) }
        let autoToday = engine.autoHandledTodayCount
        if autoToday > 0 { parts.append(T("今日自动 \(autoToday)", "\(autoToday) handled today")) }
        if presenter.quietMode { parts.append(T("勿扰", "Do not disturb")) }
        return parts.isEmpty ? T("一切安静", "All quiet") : parts.joined(separator: " · ")
    }

    private var headerOrbMode: PulseOrbMode {
        if let top = engine.blockingAttention.first {
            return .from(severity: top.severity)
        }
        if store.activeCount > 0 {
            return .working
        }
        return .idle
    }

    private var headerOrbTones: [NocturneRing.Tone] {
        if let top = engine.blockingAttention.first {
            return [PulseOrbMode.from(severity: top.severity).tone]
        }
        let activeAgents = AgentKind.allCases.filter { kind in
            store.sessions.contains { $0.status.isActive && $0.agent == kind }
        }
        if !activeAgents.isEmpty {
            return activeAgents.map(NocturneRing.Tone.working(for:))
        }
        if store.activeCount > 0 {
            return [.working]
        }
        return [.idle]
    }

    private var expandedContent: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: presenter.topInset)

            expandedHeader
                .padding(.horizontal, hPad)
                .padding(.top, hasNotch ? Space.s : Space.l)
                .padding(.bottom, Space.m)

            ZStack(alignment: .topLeading) {
                Group {
                    switch presenter.selectedTab {
                    case .inbox:
                        VStack(spacing: 0) {
                            inboxBar.padding(.horizontal, hPad).padding(.bottom, Space.s)
                            masterFeedTab
                        }
                    case .focus:
                        FocusView(desk: desk, engine: engine, store: store, animated: presenter.showLiveActivity,
                                  onShowInbox: { select(.inbox) }, onVoiceSetup: { onOpenSettings(.voice) })
                    case .sessions: sessionsTab
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if showAutonomyDrawer {
                    Nocturne.scrim
                        .ignoresSafeArea()
                        .onTapGesture {
                            withAnimation(.easeOut(duration: 0.16)) {
                                showAutonomyDrawer = false
                            }
                        }

                    autonomyDrawerOverlay
                        .padding(.horizontal, hPad)
                        .padding(.top, Space.xxxl)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                if let message = store.lastFocusMessage {
                    Text(message)
                        .type(.micro, .medium)
                        .foregroundColor(Nocturne.title)
                        .lineLimit(1)
                        .pill(.solid(Nocturne.railRest), height: ControlSize.medium, inset: Space.m)
                        .padding(.bottom, Space.s)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .animation(.easeOut(duration: 0.2), value: store.lastFocusMessage)

            if presenter.selectedTab == .inbox { masterCommandBar }
        }
        .container(radius: Radius.xxl, inset: hPad)
    }

    private func select(_ tab: IslandTab) {
        withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
            presenter.selectedTab = tab
            presenter.prefersFocus = tab == .focus
            showAutonomyDrawer = false
        }
    }

    private var expandedHeader: some View {
        HStack(spacing: Space.m) {
            HStack(spacing: Space.s) {
                PulseOrbView(mode: headerOrbMode, tones: headerOrbTones, size: ControlSize.regular, animated: presenter.showLiveActivity)
                Text("Agent Pulse")
                    .type(.heading, .semibold)
                    .foregroundColor(Nocturne.title)
                    .fixedSize()
            }
            Spacer(minLength: Space.s)
            tabBar.fixedSize()
            Button { PulseLanguage.isEnglish.toggle() } label: {
                Text(PulseLanguage.isEnglish ? "中文" : "EN").type(.small).fixedSize()
            }
            .buttonStyle(HoverHighlightTextStyle())
            .help(T("切换界面语言，原文保持不变", "Switch the interface language. Quoted text stays as written."))
            Button {
                select(.focus)
                desk.queue.page = desk.queue.page == .record ? .decide : .record
            } label: {
                Label(T("记录", "History"), systemImage: "clock.arrow.circlepath").type(.small).fixedSize()
            }
            .buttonStyle(HoverHighlightTextStyle())
            moreMenu
            circleIconButton(icon: "chevron.up", help: T("收起 (Esc / ⌥Space)", "Collapse (Esc / ⌥Space)")) {
                showAutonomyDrawer = false
                onCollapse()
            }
        }
    }

    /// Autonomy, status and the windows that belong to the inbox.
    private var inboxBar: some View {
        HStack(spacing: Space.s) {
            autonomyPill
            Text(statusLine)
                .type(.label)
                .foregroundColor(Nocturne.faint)
                .lineLimit(1)
            Spacer(minLength: Space.s)
            if let link = MobileLinkWindow.shared.link {
                MobileLinkButton(link: link) {
                    showAutonomyDrawer = false
                    onOpenMobileLink()
                }
            }
            circleIconButton(icon: "gearshape", help: T("设置 (⌘,)", "Settings (⌘,)")) {
                showAutonomyDrawer = false
                onOpenSettings(nil)
            }
        }
    }

    private var autonomyPill: some View {
        let level = engine.autonomyLevel
        return Button {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
                showAutonomyDrawer.toggle()
            }
        } label: {
            HStack(spacing: Space.xs) {
                Text(level.shortCode)
                    .type(.micro, .bold, design: .monospaced)
                    .foregroundColor(level.accentColor)
                HStack(spacing: 0) {
                    ForEach(0..<5, id: \.self) { idx in
                        Circle()
                            .fill(idx <= level.rawValue ? level.accentColor : Nocturne.lineStrong)
                            .frame(width: Space.xs, height: Space.xs)
                    }
                }
            }
            .pill(.tinted(level.accentColor))
            .fixedSize()
        }
        .buttonStyle(Pressable(wide: true))
        .help(T("自动化滑块：\(level.shortCode) · \(level.displayName)（点击微调 L0~L4）", "Autonomy: \(level.shortCode) · \(level.displayName) (click to adjust, L0–L4)"))
    }

    private var autonomyDrawerOverlay: some View {
        let level = engine.autonomyLevel
        return VStack(alignment: .leading, spacing: Space.s) {
            HStack {
                Text(T("Master 自动化滑块", "Pulse autonomy"))
                    .type(.micro, .semibold)
                    .foregroundColor(Nocturne.title)
                Spacer()
                Text("\(level.shortCode) · \(level.displayName)")
                    .type(.micro, .bold)
                    .foregroundColor(level.accentColor)
                    .pill(.tinted(level.accentColor))
            }

            AutonomySliderControl(engine: engine)

            Text(level.subtitle)
                .type(.micro)
                .foregroundColor(Nocturne.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .surface(.solid(Nocturne.sheet))
        .shadow(color: Nocturne.scrim, radius: Space.l, y: Space.xs)
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(IslandTab.allCases) { tab in
                let selected = presenter.selectedTab == tab
                Button { select(tab) } label: {
                    Text(tab.title)
                        .type(.small, selected ? .semibold : .regular)
                        .foregroundColor(selected ? Nocturne.title : Nocturne.faint)
                        .padding(.horizontal, Space.m)
                        .frame(height: ControlSize.medium)
                        .background {
                            if selected {
                                Capsule(style: .continuous)
                                    .fill(Nocturne.railRest)
                                    .matchedGeometryEffect(id: "tab-highlight", in: tabNamespace)
                            }
                        }
                        .overlay(alignment: .topTrailing) {
                            if tab == .focus && engine.pendingCardCount > 0 && !selected {
                                Circle().fill(Nocturne.railCurrent).frame(width: Space.xs, height: Space.xs).offset(x: -Space.xs, y: Space.xs)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(Pressable(wide: true))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(Space.xs)
        .background(Capsule(style: .continuous).fill(Nocturne.facts))
    }

    private var moreMenu: some View {
        Menu {
            Button(T("连接手机…", "Connect phone…")) { onOpenMobileLink() }
            Divider()
            Button(store.isDemoMode ? T("退出 Demo 演示", "Leave demo") : T("Demo 演示", "Demo")) {
                store.toggleDemoMode()
            }
            Button(T("立即同步", "Sync now")) {
                engine.syncNow()
            }
            Divider()
            Toggle(T("勿扰（不自动弹出）", "Do not disturb (no popups)"), isOn: $presenter.quietMode)
            Toggle(T("运行时显示动态波形", "Animate while sessions run"), isOn: $presenter.showLiveActivity)
            Divider()
            Button(T("打开 BOARD.md 进度账本", "Open BOARD.md progress log")) {
                engine.openBoardMarkdown()
            }
            Button(T("编辑 policy.md 规则", "Edit policy.md rules")) {
                engine.openPolicyMarkdown()
            }
            Button(T("打开 MEMORY.md 长期记忆", "Open MEMORY.md long-term memory")) {
                engine.openMemoryMarkdown()
            }
            Divider()
            Button(T("设置…", "Settings…")) {
                onOpenSettings(nil)
            }
            Button(T("退出 Agent Pulse", "Quit Agent Pulse")) {
                onQuit()
            }
        } label: {
            // As text. A menu that shows only an image draws it in its own near-black.
            Text(Image(systemName: "ellipsis"))
                .type(.label, .semibold)
                .foregroundStyle(Nocturne.secondary)
                .disc(.raised, size: ControlSize.medium)
        }
        .menuStyle(.button)
        .buttonStyle(Pressable())
        .menuIndicator(.hidden)
        .fixedSize()
        .help(T("更多", "More"))
    }

    private func circleIconButton(icon: String, help: String, action: @escaping () -> Void) -> some View {
        RoundButton(icon: icon, label: help, action: action)
    }

    // MARK: - Master Command Bar

    private var masterCommandBar: some View {
        let isEmpty = masterInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return HStack(spacing: Space.s) {
            PulseOrbView(mode: .idle, tone: .brand, size: ControlSize.small, animated: false)

            TextField(T("问 Pulse，或让它转告某个会话…", "Ask Pulse, or have it pass something on…"), text: $masterInput)
                .textFieldStyle(.plain)
                .type(.caption)
                .foregroundColor(Nocturne.title)
                .onSubmit {
                    submitMasterInput()
                }

            VoiceInputButton(
                target: "master",
                text: $masterInput,
                size: ControlSize.compact,
                onNeedsSetup: { onOpenSettings(.voice) }
            )

            if engine.isMasterReplying {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
                    .frame(width: ControlSize.small, height: ControlSize.small)
            } else {
                SendButton(label: T("发送", "Send"), ready: !isEmpty, size: ControlSize.compact) { submitMasterInput() }
            }
        }
        .fieldSurface(focused: false, height: ControlSize.large)
        .padding(.horizontal, hPad)
        .padding(.top, Space.s)
        .padding(.bottom, Space.l)
    }

    private func submitMasterInput(_ preset: String? = nil) {
        let query = (preset ?? masterInput).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !engine.isMasterReplying else { return }
        if preset == nil {
            masterInput = ""
        }
        engine.sendMasterMessage(query)
        // The answer comes in the conversation, so that is where to look next.
        onOpenNativeSessions(.pulse)
    }

    // MARK: - Inbox

    private var masterFeedTab: some View {
        let feed = engine.mergedFeed
        let pending = feed.pending
        let activity = MasterActivityFeed(sessions: store.sessions, pending: pending, timeline: feed.timeline) {
            engine.isArchivedSession(sessionID: $0.id, agent: $0.agent)
        }
        let timeline = activity.timeline
        let runningJobs = engine.dispatchedJobs.filter { $0.status == .running }.sorted { $0.startedAt > $1.startedAt }
        let runningCount = activity.running.count + runningJobs.count
        let waitingCount = pending.count + activity.waiting.count
        let hasActivity = runningCount + waitingCount > 0

        return VStack(spacing: 0) {
            if !hasActivity && timeline.isEmpty && !engine.isProcessingEvent {
                masterEmptyState
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: Space.s) {
                        if waitingCount > 0 {
                            feedHeading(T("待确认", "Waiting for you"), count: waitingCount, color: Nocturne.caution)
                            ForEach(pending) { entry in
                                VStack(alignment: .leading, spacing: Space.xs) {
                                    pendingDecisionCard(entry.card)
                                    foldedHistory(id: entry.id, cards: entry.folded)
                                }
                                .id(entry.id)
                            }
                        }

                        ForEach(activity.waiting) { item in
                            activityRow(item)
                        }
                        ForEach(engine.conflicts) { workstream in
                            ConflictRow(workstream: workstream, sessions: engine.linkedSessions(for: workstream))
                                .modifier(FeedCardTap {
                                    onCollapse()
                                    _ = engine.focusPrimarySession(for: workstream)
                                })
                        }
                        if runningCount > 0 {
                            feedHeading(T("进行中", "Running"), count: runningCount, color: Nocturne.info)
                            ForEach(activity.running) { item in
                                activityRow(item)
                            }
                            ForEach(runningJobs) { job in
                                MasterActivityCard(agent: job.agent, title: job.projectName,
                                    status: .tool, detail: job.prompt, startedAt: job.startedAt, now: store.now,
                                    cancel: { engine.cancelDispatchedJob(job.id) })
                            }
                        }
                        if engine.isProcessingEvent {
                            HStack(spacing: Space.xs) {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.75)
                                Text(T("Master 正在研判会话回复…", "Pulse is reading a reply…"))
                                    .type(.micro)
                                    .foregroundColor(Nocturne.faint)
                            }
                            .padding(.horizontal, Space.s)
                            .padding(.vertical, Space.xs)
                            .id("master-busy")
                        }

                        ForEach(timeline.byDay(\.card.createdAt)) { day in
                            feedHeading(day.title, count: day.items.count, color: Nocturne.faint)
                            ForEach(day.items) { entry in
                                VStack(alignment: .leading, spacing: Space.xs) {
                                    timelineRow(entry.card)
                                    foldedHistory(id: entry.id, cards: entry.folded, day: entry.card.createdAt)
                                }
                                .id(entry.id)
                            }
                        }
                    }
                    .padding(.horizontal, hPad)
                    .padding(.vertical, Space.m)
                }
            }
        }
    }

    private func feedHeading(_ title: String, count: Int, color: Color) -> some View {
        HStack(spacing: Space.xs) {
            Text(title).lineLimit(1).truncationMode(.middle).layoutPriority(1)
            Text("\(count)").monospacedDigit().fixedSize()
            Rectangle().fill(color.opacity(0.2)).frame(height: Stroke.hair)
        }
        .type(.micro, .semibold)
        .foregroundColor(color)
    }

    private func activityRow(_ item: MasterActivityFeed.Activity) -> some View {
        let session = item.session
        let title = engine.sessionName(sessionID: session.id, agent: session.agent, fallback: session.projectName)
        let hasReadableBody = (session.transcriptPath?.isEmpty == false)
            || (session.toolDetail?.isEmpty == false)
            || (session.errorMessage?.isEmpty == false)
            || (session.liveActivityText?.isEmpty == false)
        if session.status == .waiting,
           let nativeItem = engine.attentionItems.first(where: { $0.primarySessionID == session.id && $0.isNativeQuestion && !$0.options.isEmpty }) {
            return AnyView(
                VStack(alignment: .leading, spacing: Space.xs) {
                    nativeQuestionInboxCard(nativeItem, session: session, title: title)
                    foldedHistory(id: item.id, cards: item.history, showLatestActions: true)
                }
            )
        }
        let detailText = (session.status == .waiting ? session.questionExcerpt : nil) ?? session.displaySubtitle
        return AnyView(VStack(alignment: .leading, spacing: Space.xs) {
            MasterActivityCard(agent: session.agent, title: title, status: session.status,
                               detail: detailText, startedAt: session.startedAt, now: store.now)
                .modifier(FeedCardTap {
                    onCollapse()
                    store.focus(session: session)
                })
                .onHover { hovering in
                    guard hasReadableBody else { return }
                    setHoveredFeedSource(.session(session), hovering: hovering)
                }
            foldedHistory(id: item.id, cards: item.history, showLatestActions: true)
        })
    }

    private func nativeQuestionInboxCard(_ item: MasterAttentionItem, session: AgentSession, title: String) -> some View {
        let opts = item.peekActionOptions
        let isReplying = (replyingCardID == item.id)
        return VStack(alignment: .leading, spacing: Space.m) {
            VStack(alignment: .leading, spacing: Space.s) {
                HStack(spacing: Space.xs) {
                    AgentTagBadge(agent: session.agent, compact: true)
                    Text(title)
                        .type(.micro, .semibold, design: .monospaced)
                        .foregroundColor(Nocturne.title)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                    Text(AgentSession.formattedElapsed(since: session.startedAt, now: store.now))
                        .type(.micro)
                        .monospacedDigit()
                        .foregroundColor(Nocturne.faint)
                    StatusPillBadge(status: session.status)
                }

                Text(MarkdownInlineRenderer.attributedString(
                    item.title,
                    fontSize: TypeSize.small.rawValue,
                    weight: .semibold,
                    baseColor: Nocturne.title,
                    boldColor: Nocturne.title,
                    allowLinks: false
                ))
                .fixedSize(horizontal: false, vertical: true)

                HStack(alignment: .bottom, spacing: Space.xs) {
                    VStack(spacing: PeekLayout.buttonSpacing) {
                        ForEach(opts) { option in
                            Button {
                                onCollapse()
                                engine.answerNativeQuestion(option: option, item: item)
                            } label: {
                                AnswerRow(
                                    title: option.displayAction,
                                    detail: option.supportingText(fallback: item.title),
                                    pick: option.isRecommended,
                                    effect: option.effectLabel(live: true),
                                    compact: true
                                )
                                .accessibilityElement(children: .combine)
                            }
                            .buttonStyle(Pressable(wide: true))
                            .help(item.actionPreview(for: option))
                        }
                    }

                    Button {
                        withAnimation(.easeOut(duration: 0.15)) {
                            if isReplying {
                                replyingCardID = nil
                            } else {
                                replyingCardID = item.id
                                inlineReplyText = ""
                            }
                        }
                    } label: {
                        Image(systemName: isReplying ? "chevron.up" : "bubble.left")
                            .type(.micro, .semibold)
                            .foregroundColor(isReplying ? Nocturne.info : Nocturne.secondary)
                            .frame(width: ControlSize.regular, height: AnswerRow.compactHeight)
                            .background(
                                RoundedRectangle(cornerRadius: Corner(radius: Radius.l, inset: Space.m).inner, style: .continuous)
                                    .fill(isReplying ? Nocturne.info.opacity(0.16) : Nocturne.raised)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: Corner(radius: Radius.l, inset: Space.m).inner, style: .continuous)
                                    .strokeBorder(isReplying ? Nocturne.info.opacity(0.42) : Nocturne.line, lineWidth: Stroke.hair)
                            )
                    }
                    .buttonStyle(Pressable())
                    .help(T("输入其他回答（填入原生 Other）", "Type another answer"))
                }

                if isReplying {
                    HStack(spacing: Space.xs) {
                        TextField(T("其他回答…", "Other answer…"), text: $inlineReplyText)
                            .textFieldStyle(.plain)
                            .type(.micro)
                            .foregroundColor(Nocturne.title)
                            .onSubmit {
                                let text = inlineReplyText.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !text.isEmpty else { return }
                                inlineReplyText = ""
                                replyingCardID = nil
                                onCollapse()
                                engine.replyNativeQuestion(text, item: item)
                            }
                        SendButton(
                            label: T("提交", "Submit"),
                            ready: !inlineReplyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                            size: ControlSize.small
                        ) {
                            let text = inlineReplyText.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !text.isEmpty else { return }
                            inlineReplyText = ""
                            replyingCardID = nil
                            onCollapse()
                            engine.replyNativeQuestion(text, item: item)
                        }
                    }
                    .fieldSurface(focused: true, height: ControlSize.medium)
                }
            }
            .surface(.tinted(Nocturne.caution))
        }
    }

    private var masterEmptyState: some View {
        VStack(spacing: Space.m) {
            Spacer()
            Image(systemName: "bolt.circle")
                .type(.display, .light)
                .foregroundColor(Nocturne.info.opacity(0.8))
            VStack(spacing: Space.xs) {
                Text(T("Master 今日永续总控", "Pulse is watching today"))
                    .type(.caption, .semibold)
                    .foregroundColor(Nocturne.title)
                Text(T("只盯各会话的回复与提问：简单收尾直接帮你推完，需要拍板的提炼出 1 句话和一键选项。", "It follows every reply and question. Simple endings are finished for you. Decisions come to you as one sentence with choices."))
                    .type(.micro)
                    .foregroundColor(Nocturne.faint)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: Space.unit * 85)
            }

            VStack(spacing: Space.xs) {
                quickPromptChip(T("汇总今天在跑的项目进度，有没有需要我拍板的？", "Sum up today’s projects. Is anything waiting for me?"))
                quickPromptChip(T("让 Codex 帮我 review 一下当前仓库最近改动", "Ask Codex to review the latest changes in this repo"))
            }

            PillButton(title: T("看看交互演示", "See the demo"), icon: "play.fill", tint: Nocturne.secondary) { store.toggleDemoMode() }
            Spacer()
        }
        .padding(.horizontal, Space.xl)
    }

    private func pendingDecisionCard(_ card: MasterDecisionCard) -> some View {
        let accent: Color = card.eventKind == "error" ? Nocturne.alert : Nocturne.caution
        let opts = Array(card.options.prefix(3))
        let isReplying = (replyingCardID == card.id)
        let excerpt = PeekReadingDocument.inlineExcerpt(from: engine.resolvedSourceExcerpt(for: card))

        return VStack(alignment: .leading, spacing: Space.m) {
            VStack(alignment: .leading, spacing: Space.s) {
                HStack(spacing: Space.xs) {
                    if let agent = card.agent {
                        AgentTagBadge(agent: agent, compact: true)
                    }
                    Text(engine.sessionName(for: card))
                        .type(.micro, .semibold, design: .monospaced)
                        .foregroundColor(Nocturne.title)
                        .lineLimit(1)

                    if card.liveGateID != nil {
                        ActivityPill(label: T("实时挂起", "Live"), color: Nocturne.settled, highlighted: true)
                    }

                    Spacer()

                    Text(relativeTime(from: card.createdAt, now: store.now))
                        .type(.micro)
                        .foregroundColor(Nocturne.faint)

                    Button {
                        engine.dismissCard(card.id)
                    } label: {
                        Image(systemName: "xmark")
                            .type(.micro, .bold)
                            .foregroundColor(Nocturne.faint)
                            .disc(.raised, size: ControlSize.small)
                    }
                    .buttonStyle(Pressable(wide: true))
                    .disabled(engine.pendingDeliveries.contains(card.id))
                    .help(T("不处理：关闭这项，会话不会收到消息", "Leave it: close this. Nothing is sent."))
                }

                Text(MarkdownInlineRenderer.attributedString(
                    card.headline,
                    fontSize: TypeSize.small.rawValue,
                    weight: .semibold,
                    baseColor: Nocturne.title,
                    boldColor: Nocturne.title,
                    allowLinks: false
                ))
                    .fixedSize(horizontal: false, vertical: true)

                if let excerpt, !excerpt.isEmpty {
                    VStack(alignment: .leading, spacing: Space.xs) {
                        HStack(spacing: Space.xs) {
                            Text(T("原文", "Original"))
                                .type(.micro, .semibold)
                                .foregroundColor(Nocturne.faint)
                            Spacer()
                            if excerpt.count > 120 || excerpt.contains("\n") {
                                Text(T("悬停看全文", "Hover to read all"))
                                    .type(.micro)
                                    .foregroundColor(Nocturne.faint.opacity(0.75))
                            }
                        }
                        MarkdownMessageView(
                            text: excerpt,
                            fontSize: TypeSize.micro.rawValue,
                            textColor: Nocturne.secondary,
                            boldColor: Nocturne.title.opacity(0.92),
                            compact: true,
                            expandsWidth: true,
                            allowLinks: false
                        )
                        .frame(maxWidth: .infinity, maxHeight: Space.unit * 18, alignment: .topLeading)
                        .clipped()
                    }
                    .surface(.card, inset: Space.s)
                }

                if let detail = card.advice, !detail.isEmpty, detail != card.headline {
                    HStack(alignment: .center, spacing: Space.xs) {
                        PulseOrbView(mode: .idle, tone: .brand, size: ControlSize.icon, animated: false)
                        Text(T("Pulse 建议", "Pulse"))
                            .type(.micro, .semibold)
                            .foregroundColor(Nocturne.warm)
                            .fixedSize()
                        Text(MarkdownInlineRenderer.attributedString(
                            detail,
                            fontSize: TypeSize.micro.rawValue,
                            baseColor: Nocturne.secondary,
                            boldColor: Nocturne.title,
                            allowLinks: false
                        ))
                        .lineLimit(2)
                    }
                }

                if engine.pendingDeliveries.contains(card.id) {
                    Text(T("正在核对原会话并发送…", "Checking the session and sending…")).font(.caption).foregroundStyle(Nocturne.info)
                } else if let problem = engine.deliveryErrors[card.id] {
                    Text(problem).font(.caption).foregroundStyle(Nocturne.caution).fixedSize(horizontal: false, vertical: true)
                }
                HStack(alignment: .bottom, spacing: Space.xs) {
                    VStack(spacing: PeekLayout.buttonSpacing) {
                        ForEach(opts) { option in
                            Button {
                                if option.kind == .focus { onCollapse() }
                                engine.executeOption(option, onCardID: card.id)
                            } label: {
                                AnswerRow(title: option.displayAction, detail: option.supportingText(fallback: card.detail ?? card.headline),
                                          pick: option.isRecommended,
                                          effect: option.effectLabel(live: card.liveGateID != nil || engine.replyDeliveryMode != .silentHook),
                                          compact: true)
                                    .accessibilityElement(children: .combine)
                            }
                            .buttonStyle(Pressable(wide: true))
                            .help(option.instruction(fallback: option.supportingText(fallback: card.headline)))
                        }
                    }

                    Button {
                        withAnimation(.easeOut(duration: 0.15)) {
                            if isReplying {
                                replyingCardID = nil
                            } else {
                                replyingCardID = card.id
                                inlineReplyText = engine.undeliveredReplies[card.id] ?? ""
                            }
                        }
                    } label: {
                        Image(systemName: isReplying ? "chevron.up" : "bubble.left")
                            .type(.micro, .semibold)
                            .foregroundColor(isReplying ? Nocturne.info : Nocturne.secondary)
                            .disc(.raised, size: ControlSize.compact)
                    }
                    .buttonStyle(Pressable(wide: true))
                    .help(T("输入自定义回复直接发给该会话", "Write a reply to this session"))
                }
                .disabled(engine.pendingDeliveries.contains(card.id))
            }
            // The whole card (except the reply box, so its text field stays clickable) jumps to the session.
            .modifier(FeedCardTap(action: openSessionAction(card), outset: Space.m))

            if isReplying {
                HStack(spacing: Space.xs) {
                    TextField(T("输入指令直接回给该会话…", "Reply to this session…"), text: $inlineReplyText)
                        .textFieldStyle(.plain)
                        .type(.micro)
                        .foregroundColor(Nocturne.title)
                        .onSubmit {
                            submitInlineReply(cardID: card.id)
                        }

                    VoiceInputButton(
                        target: "inline:\(card.id)",
                        text: $inlineReplyText,
                        size: ControlSize.compact,
                        onNeedsSetup: { onOpenSettings(.voice) }
                    )

                    SendButton(label: T("发送", "Send"),
                               ready: !inlineReplyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                               size: ControlSize.compact) { submitInlineReply(cardID: card.id) }
                }
                .surface(.field(focused: true), inset: Space.s)
            }
        }
        .surface(.tinted(accent), radius: Radius.xl)
        .onHover { hovering in
            setHoveredFeedSource(.card(card), hovering: hovering)
        }
    }

    /// Tap action that jumps to the card's session, or nil when the card has no session to go to.
    private func openSessionAction(_ card: MasterDecisionCard) -> (() -> Void)? {
        guard engine.canFocusSession(for: card) else { return nil }
        return {
            onCollapse()
            engine.focusSession(for: card)
        }
    }

    private func submitInlineReply(cardID: String) {
        let text = inlineReplyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        inlineReplyText = ""
        replyingCardID = nil
        engine.replyCustom(text, onCardID: cardID)
    }

    @ViewBuilder
    private func timelineRow(_ card: MasterDecisionCard) -> some View {
        switch card.eventKind {
        case "user":
            HStack(alignment: .bottom, spacing: Space.s) {
                Spacer(minLength: Space.unit * 14)
                timeText(card.createdAt)
                MarkdownMessageView(
                    text: card.headline,
                    fontSize: TypeSize.micro.rawValue,
                    textColor: Nocturne.title,
                    boldColor: Nocturne.title,
                    compact: true
                )
                    .textSelection(.enabled)
                    .surface(.tinted(Nocturne.info))
            }

        case "master_note":
            HStack(alignment: .bottom, spacing: Space.s) {
                MarkdownMessageView(
                    text: card.headline,
                    fontSize: TypeSize.micro.rawValue,
                    textColor: Nocturne.title.opacity(0.92),
                    boldColor: Nocturne.title
                )
                    .textSelection(.enabled)
                    .surface(.card)
                timeText(card.createdAt)
                Spacer(minLength: Space.xl)
            }

        default:
            if card.state == .autoHandled {
                let jobRunning = card.activeJobID.flatMap { jid in
                    engine.dispatchedJobs.first(where: { $0.id == jid })?.status == .running
                } ?? false
                let excerpt = PeekReadingDocument.inlineExcerpt(from: engine.resolvedSourceExcerpt(for: card))

                AutoHandledFeedRow(
                    card: card,
                    sessionName: engine.sessionName(for: card),
                    excerptPreview: excerpt.map(compactExcerptPreview),
                    timeLabel: timeString(card.createdAt),
                    isJobRunning: jobRunning,
                    onCancelJob: {
                        if let jid = card.activeJobID {
                            engine.cancelDispatchedJob(jid)
                        }
                    },
                    onAskNextTime: {
                        engine.teachAskNextTime(card: card)
                    },
                    onHoverChanged: { hovering in
                        guard cardHasReadableContent(card, excerpt: excerpt) else { return }
                        setHoveredFeedSource(.card(card), hovering: hovering)
                    }
                )
                .modifier(FeedCardTap(action: openSessionAction(card)))
            } else {
                receiptRow(card)
            }
        }
    }

    /// Compact receipt for a handled card with an inline snippet of the session's original excerpt;
    /// hovering opens the full side reading window.
    /// `day` is the day the row is listed under; a row from another day also names its date.
    private func receiptRow(_ card: MasterDecisionCard, day: Date? = nil) -> some View {
        let isStale = card.state == .expired
        let tag: String? = isStale ? T("已过时", "Expired") : card.chosenOptionLabel.map(StateName.shown)
        let excerpt = PeekReadingDocument.inlineExcerpt(from: engine.resolvedSourceExcerpt(for: card))
        let preview = excerpt.map(compactExcerptPreview)

        return VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.s) {
                Image(systemName: isStale ? "clock.arrow.circlepath" : "checkmark.circle.fill")
                    .type(.micro)
                    .foregroundColor(Nocturne.faint)
                if let agent = card.agent {
                    AgentIcon(agent.mark, size: ControlSize.mark, speaks: true)
                }
                Text(engine.sessionName(for: card))
                    .type(.micro, .medium, design: .monospaced)
                    .foregroundColor(Nocturne.secondary)
                    .lineLimit(1)
                Text(MarkdownInlineRenderer.attributedString(
                    card.headline,
                    fontSize: TypeSize.micro.rawValue,
                    baseColor: Nocturne.faint,
                    boldColor: Nocturne.secondary,
                    codeColor: Nocturne.info.opacity(0.75),
                    allowLinks: false
                ))
                    .strikethrough(isStale, color: Nocturne.faint.opacity(0.6))
                    .lineLimit(1)
                Spacer()
                if let tag {
                    Text(tag)
                        .type(.micro, .medium)
                        .foregroundColor(Nocturne.secondary)
                        .lineLimit(1)
                        .pill(.raised, height: ControlSize.small)
                }
                timeText(card.createdAt, day: day)
            }

            if let preview, !preview.isEmpty {
                HStack(alignment: .top, spacing: Space.xs) {
                    Capsule(style: .continuous)
                        .fill(isStale ? Nocturne.line : Nocturne.lineStrong)
                        .frame(width: Stroke.accent)
                    Text(MarkdownInlineRenderer.attributedString(
                        preview,
                        fontSize: TypeSize.micro.rawValue,
                        baseColor: isStale ? Nocturne.faint.opacity(0.75) : Nocturne.secondary.opacity(0.88),
                        boldColor: Nocturne.secondary,
                        codeColor: Nocturne.info.opacity(0.75),
                        allowLinks: false
                    ))
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.leading, Space.l)
            }
        }
        .surface(.card)
        .modifier(FeedCardTap(action: openSessionAction(card)))
        .onHover { hovering in
            guard cardHasReadableContent(card, excerpt: excerpt) else { return }
            setHoveredFeedSource(.card(card), hovering: hovering)
        }
    }

    private func cardHasReadableContent(_ card: MasterDecisionCard, excerpt: String?) -> Bool {
        if let excerpt, !excerpt.isEmpty { return true }
        if engine.resolvedTranscriptPath(for: card) != nil { return true }
        if let detail = card.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
            return true
        }
        return false
    }

    private func setHoveredFeedSource(_ source: FeedReadingSource, hovering: Bool) {
        if hovering {
            presenter.hoveredFeedSource = source
        } else if presenter.hoveredFeedSource?.targetID == source.targetID {
            presenter.hoveredFeedSource = nil
        }
    }

    private func compactExcerptPreview(_ text: String) -> String {
        text.components(separatedBy: .newlines)
            .map { line -> String in
                var trimmed = line.trimmingCharacters(in: .whitespaces)
                while trimmed.hasPrefix("#") || trimmed.hasPrefix(">") {
                    trimmed.removeFirst()
                    trimmed = trimmed.trimmingCharacters(in: .whitespaces)
                }
                return trimmed
            }
            .filter { !$0.isEmpty && !$0.hasPrefix("```") && !$0.hasPrefix("~~~") }
            .prefix(4)
            .joined(separator: " ")
    }

    /// "已合并 N 条" toggle under a session's latest card; expands into the older cards' receipts.
    @ViewBuilder
    private func foldedHistory(id: String, cards: [MasterDecisionCard], day: Date = Date(),
                               showLatestActions: Bool = false) -> some View {
        if !cards.isEmpty {
            let expanded = expandedMergeIDs.contains(id)
            let staleCount = cards.filter { $0.state == .expired || $0.state == .pending }.count
            VStack(alignment: .leading, spacing: Space.xs) {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) {
                        if expanded {
                            expandedMergeIDs.remove(id)
                        } else {
                            expandedMergeIDs.insert(id)
                        }
                    }
                } label: {
                    HStack(spacing: Space.xs) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .type(.micro, .bold)
                        Text(staleCount > 0
                             ? T("已合并同会话 \(cards.count) 条更早消息（\(staleCount) 条已过时）", "\(cards.count) earlier from this session (\(staleCount) expired)")
                             : T("已合并同会话 \(cards.count) 条更早消息", "\(cards.count) earlier from this session"))
                            .type(.micro, .medium)
                    }
                    .foregroundColor(Nocturne.faint)
                    .padding(.horizontal, Space.s)
                    .padding(.vertical, Space.xs)
                    .contentShape(Rectangle())
                }
                .buttonStyle(Pressable(wide: true))

                if expanded {
                    ForEach(cards) { card in
                        if showLatestActions && card.id == cards.first?.id {
                            timelineRow(card)
                        } else {
                            receiptRow(card, day: day)
                        }
                    }
                }
            }
            .padding(.leading, Space.m)
        }
    }

    private func quickPromptChip(_ prompt: String) -> some View {
        Button {
            submitMasterInput(prompt)
        } label: {
            HStack(spacing: Space.xs) {
                Image(systemName: "arrow.turn.down.right")
                    .type(.micro)
                    .foregroundColor(Nocturne.info)
                Text(prompt)
                    .type(.micro, .medium)
                    .foregroundColor(Nocturne.secondary)
                Spacer()
            }
            .surface(.card)
            .frame(maxWidth: Space.unit * 88)
        }
        .buttonStyle(Pressable(wide: true))
    }

    // MARK: - Sessions

    private var sessionsTab: some View {
        SessionsTab(live: Dictionary(store.sessions.map { ($0.id, $0.status) }, uniquingKeysWith: { first, _ in first })) { target in
            showAutonomyDrawer = false
            onOpenNativeSessions(target)
        }
        .padding(.horizontal, hPad)
        .padding(.bottom, Space.m)
    }

    // MARK: - Small UI Helpers

    private func timeText(_ date: Date, day: Date? = nil) -> some View {
        let sameDay = Calendar.current.isDate(date, inSameDayAs: day ?? date)
        let prefix = sameDay ? "" : date.formatted(.dateTime.month(.defaultDigits).day().locale(PulseLanguage.locale)) + " "
        return Text(prefix + timeString(date))
            .type(.micro, design: .monospaced)
            .foregroundColor(Nocturne.faint)
            .monospacedDigit()
            .fixedSize()
    }

    private func timeString(_ date: Date) -> String {
        let df = DateFormatter()
        df.dateFormat = "HH:mm"
        return df.string(from: date)
    }

    private func relativeTime(from date: Date, now: Date) -> String {
        let sec = max(0, Int(now.timeIntervalSince(date)))
        if sec < 60 { return T("刚刚", "Just now") }
        if sec < 3600 { return "\(sec / 60)m" }
        if sec < 86400 { return "\(sec / 3600)h" }
        return "\(sec / 86400)d"
    }
}

/// Makes a Master feed card clickable as a whole: hover brightens it, shows the pointer, and a tap
/// runs `action` (jump to the card's session). Buttons inside the card keep their own actions.
private struct FeedCardTap: ViewModifier {
    let action: (() -> Void)?
    /// How far the highlight reaches past the content, up to the card's own edge.
    var outset = Space.none
    @State private var isHovered = false
    @Environment(\.corner) private var corner

    func body(content: Content) -> some View {
        if let action {
            let shape = RoundedRectangle(cornerRadius: corner?.inner ?? Radius.m, style: .continuous)
            content
                .overlay(
                    shape.fill(isHovered ? Nocturne.card : .clear)
                        .padding(-outset)
                        .allowsHitTesting(false)
                )
                .contentShape(Rectangle())
                .onHover { isHovered = $0 }
                .onTapGesture(perform: action)
                .pointingHandCursor()
                .help(T("点击切到对应会话窗口", "Open the session window"))
        } else {
            content
        }
    }
}

private struct AutoHandledFeedRow: View {
    let card: MasterDecisionCard
    let sessionName: String
    let excerptPreview: String?
    let timeLabel: String
    let isJobRunning: Bool
    let onCancelJob: () -> Void
    let onAskNextTime: () -> Void
    var onHoverChanged: (Bool) -> Void = { _ in }

    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.s) {
                Image(systemName: "checkmark.circle.fill")
                    .type(.micro)
                    .foregroundColor(Nocturne.settled)

                if let agent = card.agent {
                    AgentIcon(agent.mark, size: ControlSize.mark, speaks: true)
                }

                Text(sessionName)
                    .type(.micro, .semibold, design: .monospaced)
                    .foregroundColor(Nocturne.secondary)
                    .lineLimit(1)

                Text(MarkdownInlineRenderer.attributedString(
                    card.headline,
                    fontSize: TypeSize.micro.rawValue,
                    baseColor: Nocturne.title.opacity(0.9),
                    boldColor: Nocturne.title,
                    allowLinks: false
                ))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: Space.xs)

                if isHovered {
                    HStack(spacing: Space.xs) {
                        if isJobRunning {
                            Button(T("中止", "Stop"), action: onCancelJob)
                                .type(.micro, .semibold)
                                .foregroundColor(Nocturne.alert)
                                .buttonStyle(Pressable(wide: true))
                        }
                        if card.canRevert {
                            Button(T("以后问我", "Ask me next time"), action: onAskNextTime)
                                .type(.micro, .medium)
                                .foregroundColor(Nocturne.caution)
                                .buttonStyle(Pressable(wide: true))
                        }
                    }
                    .transition(.opacity)
                } else if let note = card.chosenOptionLabel.map(StateName.shown), !note.isEmpty {
                    Text(note)
                        .type(.micro)
                        .foregroundColor(Nocturne.caution)
                }
                Text(timeLabel)
                    .type(.micro, design: .monospaced)
                    .foregroundColor(Nocturne.faint)
                    .monospacedDigit()
                    .fixedSize()
            }

            if let excerptPreview, !excerptPreview.isEmpty {
                HStack(alignment: .top, spacing: Space.xs) {
                    Capsule(style: .continuous)
                        .fill(Nocturne.settled.opacity(0.32))
                        .frame(width: Stroke.accent)
                    Text(MarkdownInlineRenderer.attributedString(
                        excerptPreview,
                        fontSize: TypeSize.micro.rawValue,
                        baseColor: Nocturne.secondary.opacity(0.9),
                        boldColor: Nocturne.title.opacity(0.9),
                        codeColor: Nocturne.info.opacity(0.85),
                        allowLinks: false
                    ))
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.leading, Space.l)
            }
        }
        .surface(.tinted(Nocturne.settled))

        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
            onHoverChanged(hovering)
        }
    }
}
