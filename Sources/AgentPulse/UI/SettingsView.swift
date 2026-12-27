import AppKit
import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable {
    case general
    case automation
    case notifications
    case voice
    case hooks
    case permissions

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general:       return T("通用", "General")
        case .automation:    return T("自动化", "Autonomy")
        case .notifications: return T("灵动岛与通知", "Island & alerts")
        case .voice:         return T("语音输入", "Voice input")
        case .hooks:         return "Hooks"
        case .permissions:   return T("权限", "Permissions")
        }
    }

    var subtitle: String {
        switch self {
        case .general:       return T("Master 永续大脑通道与本地数据文件", "The model behind Pulse, and your local files")
        case .automation:    return T("Master 自动推进的权限边界（L0 ~ L4）", "What Pulse may do alone (L0–L4)")
        case .notifications: return T("灵动岛所在的显示器、提示音与勿扰", "Which display, sounds and do not disturb")
        case .voice:         return T("用 Cohere Transcribe 把语音转成文字（本机或 API），填进回复与指令输入框", "Turns speech into text with Cohere Transcribe, on this Mac or through the API")
        case .hooks:         return T("仅在会话回复（Stop）时唤醒 Master，提问与工具只读同步不卡住原生交互", "Pulse wakes only when a session stops. Questions and tools never block it.")
        case .permissions:   return T("精准切窗与标签定位所需的系统权限", "System access needed to open the exact window or tab")
        }
    }

    var icon: String {
        switch self {
        case .general:       return "gearshape"
        case .automation:    return "slider.horizontal.3"
        case .notifications: return "bell.badge"
        case .voice:         return "mic"
        case .hooks:         return "bolt.horizontal.circle"
        case .permissions:   return "lock.shield"
        }
    }
}

/// Selection lives outside the view so menu items can open the window on a specific pane.
@MainActor
final class SettingsNavigation: ObservableObject {
    @Published var section: SettingsSection = .general
}

struct SettingsView: View {
    @ObservedObject var navigation: SettingsNavigation
    @ObservedObject var presenter: IslandPresenter
    @ObservedObject var store: StateStore
    @ObservedObject var engine: WorkstreamEngine
    @ObservedObject var hookManager: HookManager

    @State private var accessibilityTrusted: Bool = SessionFocuser.hasAccessibilityPermission
    @State private var customModelDraft: String = ""
    @State private var modelFilterText: String = ""

    static let sidebarWidth: CGFloat = 188

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle()
                .fill(Nocturne.line)
                .frame(width: Stroke.hair)
            detail
        }
        .background(Nocturne.ground)
        // Content runs under the transparent title bar; the sidebar reserves room for the traffic lights.
        .ignoresSafeArea()
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshStatuses()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            refreshStatuses()
        }
        .onChange(of: navigation.section) { _, _ in
            refreshStatuses()
        }
    }

    private func refreshStatuses() {
        accessibilityTrusted = SessionFocuser.hasAccessibilityPermission
        VoiceInputController.shared.refreshPermission()
        hookManager.refreshStatuses()
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Leaves room for the transparent title bar's traffic lights.
            Color.clear.frame(height: ControlSize.large)

            ForEach(SettingsSection.allCases) { section in
                sidebarRow(section)
            }

            Spacer()

            HStack(spacing: Space.s) {
                PulseOrbView(
                    mode: engine.socketOnline ? .working : .idle,
                    size: ControlSize.small,
                    animated: false
                )
                VStack(alignment: .leading, spacing: 0) {
                    Text("Agent Pulse")
                        .type(.label, .semibold)
                        .foregroundColor(Nocturne.secondary)
                    Text(versionString)
                        .type(.label, design: .monospaced)
                        .foregroundColor(Nocturne.faint)
                }
            }
            .padding(.horizontal, Space.m)
            .padding(.bottom, Space.l)
        }
        .padding(.horizontal, Space.m)
        .frame(width: Self.sidebarWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Nocturne.facts)
    }

    private var versionString: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        return "v\(version)"
    }

    private func sidebarRow(_ section: SettingsSection) -> some View {
        let selected = navigation.section == section
        return Button {
            navigation.section = section
        } label: {
            HStack(spacing: Space.s) {
                Image(systemName: section.icon)
                    .type(.small, .semibold)
                    .frame(width: ControlSize.small)
                    .foregroundColor(selected ? Nocturne.info : Nocturne.secondary)
                Text(section.title)
                    .type(.small, selected ? .semibold : .medium)
                    .foregroundColor(selected ? Nocturne.title : Nocturne.secondary)
                Spacer(minLength: 0)
                if section == .general, engine.activeConfiguredModel.isEmpty {
                    StatusDot(color: Nocturne.caution)
                }
                if section == .hooks, installedHookCount < hookManager.statuses.count {
                    StatusDot(color: Nocturne.caution)
                }
                if section == .permissions, !accessibilityTrusted {
                    StatusDot(color: Nocturne.caution)
                }
            }
            .surface(.quiet, inset: Space.s, radius: Radius.s, hovered: selected)
        }
        .buttonStyle(Pressable(wide: true))
    }

    private var installedHookCount: Int {
        hookManager.statuses.filter(\.isInstalled).count
    }

    // MARK: - Detail

    private var detail: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(navigation.section.title)
                    .type(.heading, .semibold)
                    .foregroundColor(Nocturne.title)
                Text(navigation.section.subtitle)
                    .type(.label)
                    .foregroundColor(Nocturne.faint)
            }
            .padding(.horizontal, Space.xxxl)
            .padding(.top, Space.unit * 10)
            .padding(.bottom, Space.l)

            Group {
                switch navigation.section {
                case .hooks:
                    // HookSetupView scrolls its own list, so it takes the remaining height directly.
                    HookSetupView(hookManager: hookManager)
                        .padding(.horizontal, Space.xxxl)
                        .padding(.bottom, Space.xl)
                default:
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: Space.m) {
                            switch navigation.section {
                            case .general:       generalPane
                            case .automation:    automationPane
                            case .notifications: notificationsPane
                            case .voice:         VoiceSettingsPane()
                            case .permissions:   permissionsPane
                            case .hooks:         EmptyView()
                            }
                        }
                        .padding(.horizontal, Space.xxxl)
                        .padding(.bottom, Space.xxl)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Panes

    private var generalPane: some View {
        let backend = engine.brainBackend
        let selectedModel = engine.configuredModel(for: backend)
        let fetchedModels = engine.availableModelsByBackend[backend] ?? []
        let fetchSource = engine.modelFetchSourceByBackend[backend]
        let fetchError = engine.modelFetchErrorByBackend[backend]
        let isFetching = engine.fetchingModelBackends.contains(backend)
        let query = modelFilterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filteredModels = query.isEmpty ? fetchedModels : fetchedModels.filter {
            $0.id.lowercased().contains(query) || $0.displayName.lowercased().contains(query)
        }

        return Group {
            SectionCard(title: T("界面语言", "Language"), caption: T("只切换界面文字，会话原文保持不变", "Changes the interface only. Conversations stay as written.")) {
                HStack(spacing: Space.s) {
                    // Each language is named in itself, so it can be found from the other one.
                    ChoiceRow(title: "中文", on: !PulseLanguage.isEnglish) { PulseLanguage.isEnglish = false }
                    ChoiceRow(title: "English", on: PulseLanguage.isEnglish) { PulseLanguage.isEnglish = true }
                }
                .accessibilityIdentifier("settings.language")
            }

            SectionCard(title: T("Master 永续大脑通道", "Model provider"), caption: T("仅使用所选 CLI 与精确模型，不做任何跨通道或默认模型 fallback", "Uses only the CLI and model you choose. It never falls back to another.")) {
                HStack {
                    Text(T("通信套接字", "Socket"))
                        .type(.label, .medium)
                        .foregroundColor(Nocturne.secondary)
                    Spacer()
                    HStack(spacing: Space.xs) {
                        StatusDot(color: engine.socketOnline ? Nocturne.settled : Nocturne.alert)
                        Text(engine.socketOnline ? T("在线", "Online") : T("离线", "Offline"))
                            .type(.label, .bold, design: .monospaced)
                            .foregroundColor(engine.socketOnline ? Nocturne.settled : Nocturne.alert)
                    }
                }

                VStack(spacing: Space.xs) {
                    ForEach(MasterBrainBackend.allCases) { item in
                        backendRow(item)
                    }
                }
            }

            SectionCard(
                title: T("精确模型配置 · \(backend.displayName)", "Model · \(backend.displayName)"),
                caption: T("先拉取当前通道的真实模型列表再精确选择；未配置模型时不会回退到 CLI 全局默认模型", "Load the provider’s real model list, then choose one. Without a choice, the CLI default is not used.")
            ) {
                HStack(spacing: Space.s) {
                    StatusDot(color: selectedModel.isEmpty ? Nocturne.caution : Nocturne.settled)
                    if selectedModel.isEmpty {
                        Text(T("未配置模型（Master 将跳过 LLM 调用，不 fallback）", "No model chosen (Pulse makes no model calls)"))
                            .type(.label, .medium)
                            .foregroundColor(Nocturne.caution)
                    } else {
                        Text(T("已锁定：", "In use:"))
                            .type(.label)
                            .foregroundColor(Nocturne.secondary)
                        Text(selectedModel)
                            .type(.label, .semibold, design: .monospaced)
                            .foregroundColor(Nocturne.info)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    if !selectedModel.isEmpty {
                        PillButton(title: T("清空", "Clear"), tint: Nocturne.secondary) {
                            engine.setConfiguredModel("", for: backend)
                            customModelDraft = ""
                        }
                    }
                    PillButton(
                        title: isFetching ? T("拉取中…", "Loading…") : (fetchedModels.isEmpty ? T("拉取模型列表", "Load models") : T("刷新列表", "Refresh")),
                        weight: .soft
                    ) {
                        engine.fetchAvailableModels(for: backend)
                    }
                    .disabled(isFetching)
                }

                if isFetching {
                    HStack(spacing: Space.s) {
                        ProgressView()
                            .controlSize(.small)
                        Text(T("正在拉取 \(backend.displayName) 可用模型列表…", "Loading models from \(backend.displayName)…"))
                            .type(.label)
                            .foregroundColor(Nocturne.secondary)
                    }
                    .padding(.vertical, Space.xs)
                }

                if let fetchError, !fetchError.isEmpty {
                    Text(fetchError)
                        .type(.label)
                        .foregroundColor(Nocturne.alert)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !fetchedModels.isEmpty {
                    HStack(spacing: Space.s) {
                        if let fetchSource {
                            Text(T("来源：\(fetchSource) · 共 \(fetchedModels.count) 个", "Source: \(fetchSource) · \(fetchedModels.count) models"))
                                .type(.label, design: .monospaced)
                                .foregroundColor(Nocturne.faint)
                        }
                        Spacer()
                        if fetchedModels.count > 6 {
                            TextField(T("筛选模型（如 low / hydrogen / haiku）", "Filter models (low, hydrogen, haiku…)"), text: $modelFilterText)
                                .textFieldStyle(.plain)
                                .type(.label)
                                .foregroundColor(Nocturne.title)
                                .frame(width: Space.unit * 53)
                                .surface(.field(focused: false), inset: Space.s)
                        }
                    }

                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(spacing: Space.xs) {
                            ForEach(filteredModels) { option in
                                modelOptionRow(option, selected: selectedModel == option.id) {
                                    engine.setConfiguredModel(option.id, for: backend)
                                    customModelDraft = option.id
                                }
                            }
                            if filteredModels.isEmpty {
                                Text(T("没有匹配「\(modelFilterText)」的模型", "No models match “\(modelFilterText)”"))
                                    .type(.label)
                                    .foregroundColor(Nocturne.faint)
                                    .padding(.vertical, Space.s)
                            }
                        }
                        .padding(.vertical, Space.xs)
                    }
                    .frame(maxHeight: Space.unit * 52)
                }

                Divider().overlay(Nocturne.line)

                HStack(spacing: Space.s) {
                    TextField(T("手动输入精确 Model ID", "Or type an exact model ID"), text: $customModelDraft)
                        .textFieldStyle(.plain)
                        .type(.label, design: .monospaced)
                        .foregroundColor(Nocturne.title)
                        .surface(.field(focused: false), inset: Space.s)
                        .onSubmit {
                            applyCustomModel(for: backend)
                        }
                    PillButton(
                        title: T("应用", "Apply"),
                        weight: .main,
                        tint: Nocturne.info
                    ) {
                        applyCustomModel(for: backend)
                    }
                    .disabled(customModelDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || customModelDraft.trimmingCharacters(in: .whitespacesAndNewlines) == selectedModel)
                }
            }
            .onAppear {
                customModelDraft = engine.configuredModel(for: engine.brainBackend)
                if engine.availableModelsByBackend[engine.brainBackend] == nil {
                    engine.fetchAvailableModels(for: engine.brainBackend)
                }
            }
            .onChange(of: engine.brainBackend) { _, newBackend in
                customModelDraft = engine.configuredModel(for: newBackend)
                modelFilterText = ""
                if engine.availableModelsByBackend[newBackend] == nil {
                    engine.fetchAvailableModels(for: newBackend)
                }
            }

            SectionCard(title: T("本地数据文件", "Local files"), caption: T("全部存放于 ~/.agent-pulse/", "All kept in ~/.agent-pulse/")) {
                fileRow(title: "MEMORY.md", detail: T("Pulse 记住的长期背景与偏好", "Long-term memory and preferences")) { engine.openMemoryMarkdown() }
                fileRow(title: "policy.md", detail: T("Master 自动推进时遵循的规则", "Rules Pulse follows when it acts alone")) { engine.openPolicyMarkdown() }
                fileRow(title: "BOARD.md", detail: T("Project → Workstream 进度账本", "Progress log by project and branch")) { engine.openBoardMarkdown() }
            }
        }
    }

    private func applyCustomModel(for backend: MasterBrainBackend) {
        let trimmed = customModelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        engine.setConfiguredModel(trimmed, for: backend)
        customModelDraft = trimmed
    }

    private func modelOptionRow(_ option: MasterModelOption, selected: Bool, onSelect: @escaping () -> Void) -> some View {
        Button(action: onSelect) {
            HStack(spacing: Space.s) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .type(.label, .medium)
                    .foregroundColor(selected ? Nocturne.info : Nocturne.faint)
                VStack(alignment: .leading, spacing: 0) {
                    Text(option.displayName)
                        .type(.label, selected ? .semibold : .regular)
                        .foregroundColor(Nocturne.title)
                        .lineLimit(1)
                    if option.displayName != option.id {
                        Text(option.id)
                            .type(.label, design: .monospaced)
                            .foregroundColor(selected ? Nocturne.info.opacity(0.9) : Nocturne.faint)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: Space.s)
                if selected {
                    Text(T("已选中", "Selected"))
                        .type(.label, .semibold)
                        .foregroundColor(Nocturne.info)
                }
            }
            .surface(.choice(on: selected), inset: Space.s)
        }
        .buttonStyle(Pressable(wide: true))
    }

    private func backendRow(_ backend: MasterBrainBackend) -> some View {
        let available = engine.detectedBackends.contains(backend)
        let selected = engine.brainBackend == backend
        let configuredModel = engine.configuredModel(for: backend)
        return Button {
            engine.brainBackend = backend
        } label: {
            HStack(spacing: Space.s) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .type(.small, .medium)
                    .foregroundColor(selected ? Nocturne.info : Nocturne.faint)
                Text(backend.shortLabel)
                    .type(.label, .bold, design: .monospaced)
                    .foregroundColor(selected ? Nocturne.info : Nocturne.secondary)
                    .frame(width: Space.unit * 9, alignment: .leading)
                Text(backend.displayName)
                    .type(.label)
                    .foregroundColor(Nocturne.title)
                Spacer(minLength: Space.s)
                if !configuredModel.isEmpty {
                    Text(configuredModel)
                        .type(.label, design: .monospaced)
                        .foregroundColor(selected ? Nocturne.info : Nocturne.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .pill(.raised, height: ControlSize.small)
                } else {
                    Text(T("未配置模型", "No model chosen"))
                        .type(.label)
                        .foregroundColor(selected ? Nocturne.caution : Nocturne.faint)
                }
                Text(available ? T("已安装", "Installed") : T("未安装", "Not installed"))
                    .type(.label)
                    .foregroundColor(available ? Nocturne.settled : Nocturne.faint)
            }
            .surface(.choice(on: selected), inset: Space.s)
        }
        .buttonStyle(Pressable(wide: true))
    }

    private func fileRow(title: String, detail: String, open: @escaping () -> Void) -> some View {
        HStack(spacing: Space.s) {
            Image(systemName: "doc.text")
                .type(.small)
                .foregroundColor(Nocturne.faint)
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .type(.label, .medium, design: .monospaced)
                    .foregroundColor(Nocturne.title)
                Text(detail)
                    .type(.label)
                    .foregroundColor(Nocturne.faint)
            }
            Spacer()
            PillButton(title: T("打开", "Open"), tint: Nocturne.title, action: open)
        }
    }

    private var automationPane: some View {
        let level = engine.autonomyLevel
        return Group {
            SectionCard(title: T("自动化程度", "Autonomy level")) {
                HStack {
                    Text("\(level.shortCode) · \(level.displayName)")
                        .type(.small, .semibold)
                        .foregroundColor(level.accentColor)
                    Spacer()
                }
                AutonomySliderControl(engine: engine)
                Text(level.subtitle)
                    .type(.label)
                    .foregroundColor(Nocturne.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            SectionCard(title: T("回复投递方式", "How replies are delivered"), caption: T("控制你在卡片上点击选项或输入回复时，如何送到原会话", "How a choice or reply on a card reaches the session")) {
                VStack(alignment: .leading, spacing: Space.s) {
                    HStack(spacing: Space.s) {
                        ForEach(ReplyDeliveryMode.allCases, id: \.self) { mode in
                            replyDeliveryModeButton(mode)
                        }
                    }
                    Text(engine.replyDeliveryMode.subtitle)
                        .type(.label)
                        .foregroundColor(Nocturne.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            SectionCard(title: T("各档位说明", "What each level does"), caption: T("超出权限或涉及外部副作用时，一律转为直接操作卡片交给你拍板", "Anything beyond the level, or with outside effects, comes to you as a card")) {
                VStack(alignment: .leading, spacing: Space.s) {
                    ForEach(MasterAutonomyLevel.allCases) { lvl in
                        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                            Text(lvl.shortCode)
                                .type(.label, .bold, design: .monospaced)
                                .foregroundColor(lvl.accentColor)
                                .frame(width: ControlSize.compact, alignment: .leading)
                            Text(lvl.displayName)
                                .type(.label, .medium)
                                .foregroundColor(lvl == level ? Nocturne.title : Nocturne.secondary)
                                .frame(width: Space.unit * 23, alignment: .leading)
                            Text(lvl.subtitle)
                                .type(.label)
                                .foregroundColor(Nocturne.faint)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }

    private func replyDeliveryModeButton(_ mode: ReplyDeliveryMode) -> some View {
        let selected = engine.replyDeliveryMode == mode
        return Button {
            engine.replyDeliveryMode = mode
        } label: {
            HStack(spacing: Space.xs) {
                StatusDot(color: selected ? Nocturne.info : Nocturne.lineStrong)
                Text(mode.displayName)
                    .type(.small, selected ? .semibold : .medium)
                    .foregroundColor(selected ? Nocturne.title : Nocturne.secondary)
            }
            .surface(.choice(on: selected), inset: Space.s)
        }
        .buttonStyle(Pressable(wide: true))
    }

    private var notificationsPane: some View {
        Group {
            IslandDisplayPicker(presenter: presenter)
            reminderCard
        }
    }

    private var reminderCard: some View {
        SectionCard(title: T("提醒方式", "Alerts")) {
            SettingsToggleRow(
                title: T("声音提示", "Sound"),
                detail: T("需要你拍板弹出灵动岛时播放轻量提示音", "A soft sound when a question opens the island"),
                isOn: $store.soundEnabled
            )
            Divider().overlay(Nocturne.line)
            SettingsToggleRow(
                title: T("勿扰", "Do not disturb"),
                detail: T("不自动弹出；需要你确认的事项只在刘海两侧亮起", "No popups. Questions only light up beside the notch."),
                isOn: $presenter.quietMode
            )
            Divider().overlay(Nocturne.line)
            SettingsToggleRow(
                title: T("运行时显示动态波形", "Animate while sessions run"),
                detail: T("刘海两侧常驻图标与运行数；开启后 Agent 运行时图标变为动态波形", "The icon beside the notch turns into a waveform while an agent runs"),
                isOn: $presenter.showLiveActivity
            )
        }
        .onChange(of: store.soundEnabled) { _, newVal in
            store.notificationsEnabled = newVal
        }
    }

    private var permissionsPane: some View {
        SectionCard(title: T("辅助功能", "Accessibility")) {
            HStack(alignment: .top, spacing: Space.s) {
                StatusDot(color: accessibilityTrusted ? Nocturne.settled : Nocturne.caution)
                    .padding(.top, Space.xs)
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text(accessibilityTrusted ? T("精准切窗与标签定位已就绪", "Ready to open the exact window or tab") : T("建议开启「辅助功能」权限", "Accessibility access is recommended"))
                        .type(.small, .semibold)
                        .foregroundColor(Nocturne.title)
                    Text(accessibilityTrusted
                         ? T("支持 Ghostty / Warp / iTerm2 / Cursor / Antigravity / Claude 窗口直达", "Opens Ghostty, Warp, iTerm2, Cursor, Antigravity and Claude windows directly")
                         : T("未授权时仅能切到对应 App，无法在多窗口中精准抬起目标 session", "Without it, Pulse can open the app but not pick the right window"))
                        .type(.label)
                        .foregroundColor(Nocturne.faint)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if !accessibilityTrusted {
                    PillButton(title: T("立即授权", "Allow"), weight: .main, tint: Nocturne.caution) {
                        SessionFocuser.requestAccessibilityPermission()
                    }
                }
            }
        }
    }
}

// MARK: - Display picker

private struct IslandDisplayPicker: View {
    @ObservedObject var presenter: IslandPresenter
    @State private var screens: [ScreenInfo] = ScreenInfo.current()

    struct ScreenInfo: Identifiable, Equatable {
        let id: CGDirectDisplayID
        let name: String
        let size: CGSize
        let isPrimary: Bool
        let hasNotch: Bool

        static func current() -> [ScreenInfo] {
            NSScreen.screens.enumerated().map { index, screen in
                ScreenInfo(
                    id: screen.displayID,
                    name: screen.localizedName,
                    size: screen.frame.size,
                    isPrimary: index == 0,
                    hasNotch: screen.hasNotch
                )
            }
        }
    }

    var body: some View {
        SectionCard(title: T("显示器", "Display"), caption: T("灵动岛显示在哪块屏幕顶部；拔掉所选显示器时自动回到「自动」的位置", "Where the island sits. If that display is unplugged, it goes back to Automatic.")) {
            VStack(spacing: Space.xs) {
                row(
                    choice: .auto,
                    title: T("自动", "Automatic"),
                    detail: T("优先带刘海的内建屏，没有时用主显示器", "The built-in display with a notch, otherwise the main display"),
                    resolvedID: IslandDisplayChoice.auto.resolve()?.displayID
                )
                row(
                    choice: .primary,
                    title: T("主显示器", "Main display"),
                    detail: T("菜单栏所在的显示器", "The display with the menu bar"),
                    resolvedID: IslandDisplayChoice.primary.resolve()?.displayID
                )
                ForEach(screens) { screen in
                    row(
                        choice: .display(id: screen.id, name: screen.name),
                        title: screen.name,
                        detail: detail(for: screen),
                        resolvedID: screen.id
                    )
                }
                if case let .display(id, name) = presenter.displayChoice,
                   !screens.contains(where: { $0.id == id || $0.name == name }) {
                    row(
                        choice: presenter.displayChoice,
                        title: name,
                        detail: T("未连接，暂时按「自动」放置", "Not connected. Using Automatic for now."),
                        resolvedID: nil
                    )
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            screens = ScreenInfo.current()
        }
    }

    private func detail(for screen: ScreenInfo) -> String {
        var parts = ["\(Int(screen.size.width)) × \(Int(screen.size.height))"]
        if screen.isPrimary { parts.append(T("主显示器", "Main display")) }
        if screen.hasNotch { parts.append(T("刘海屏", "Notch")) }
        return parts.joined(separator: " · ")
    }

    private func isSelected(_ choice: IslandDisplayChoice) -> Bool {
        switch (presenter.displayChoice, choice) {
        case (.auto, .auto), (.primary, .primary):
            return true
        case let (.display(a, aName), .display(b, bName)):
            // A reconnected display can come back under a new ID; the name still identifies it.
            return a == b || (aName == bName && !screens.contains(where: { $0.id == a }))
        default:
            return false
        }
    }

    private func row(choice: IslandDisplayChoice, title: String, detail: String, resolvedID: CGDirectDisplayID?) -> some View {
        let selected = isSelected(choice)
        let hostsIsland = selected && resolvedID != nil && resolvedID == presenter.activeDisplayID
        return Button {
            presenter.displayChoice = choice
        } label: {
            HStack(spacing: Space.s) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .type(.small, .medium)
                    .foregroundColor(selected ? Nocturne.info : Nocturne.faint)
                VStack(alignment: .leading, spacing: 0) {
                    Text(title)
                        .type(.label, .medium)
                        .foregroundColor(Nocturne.title)
                        .lineLimit(1)
                    Text(detail)
                        .type(.label)
                        .foregroundColor(Nocturne.faint)
                        .lineLimit(1)
                }
                Spacer()
                if hostsIsland {
                    Text(T("灵动岛在此", "Island is here"))
                        .type(.label, .semibold)
                        .foregroundColor(Nocturne.settled)
                }
            }
            .surface(.choice(on: selected), inset: Space.s)
        }
        .buttonStyle(Pressable(wide: true))
    }
}

// MARK: - Voice input

private struct VoiceSettingsPane: View {
    @ObservedObject private var voice = VoiceInputController.shared
    @State private var keyDraft: String = ""

    var body: some View {
        Group {
            SectionCard(title: T("识别引擎", "Engine"), caption: T("手机上的录音也交给这台 Mac，用这里选的引擎和语言转写", "Recordings from the phone are transcribed here too, with the same engine and language")) {
                VStack(spacing: Space.xs) {
                    ForEach(VoiceEngine.allCases) { engine in
                        ChoiceRow(
                            title: engine.title,
                            detail: engine.detail,
                            on: voice.engine == engine
                        ) { voice.engine = engine }
                    }
                }
            }

            if voice.engine == .local {
                localModelCard
            } else {
                apiCards
            }

            languageAndMicCards
        }
        .onAppear {
            voice.refreshPermission()
            voice.refreshLocalModel()
        }
    }

    // MARK: Local engine

    private var localModelCard: some View {
        let spec = voice.localStore.spec
        return SectionCard(
            title: T("本地模型", "Local model"),
            caption: T("\(spec.displayName)，\(Self.megabytes(spec.size))，存放在 ~/.agent-pulse/models/；用 Metal 运行，转写时占用约 120～220MB 内存", "\(spec.displayName), \(Self.megabytes(spec.size)), kept in ~/.agent-pulse/models/. Runs on Metal and uses about 120–220 MB of memory while transcribing.")
        ) {
            HStack(spacing: Space.s) {
                StatusDot(color: localStatusColor)
                Text(localStatusText)
                    .type(.label, .medium)
                    .foregroundColor(localStatusColor == Nocturne.settled ? Nocturne.secondary : localStatusColor)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                localModelActions
            }
            if case let .downloading(progress) = voice.modelDownload {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .tint(Nocturne.info)
            }
            HStack(spacing: Space.xs) {
                Image(systemName: voice.cliURL == nil ? "exclamationmark.triangle" : "checkmark.circle")
                    .type(.label)
                    .foregroundColor(voice.cliURL == nil ? Nocturne.caution : Nocturne.faint)
                Text(voice.cliURL == nil
                     ? T("app 里缺少 transcribe-cli：装好 cmake（brew install cmake）后重新 make package", "transcribe-cli is missing from the app. Install cmake (brew install cmake), then run make package again.")
                     : T("transcribe-cli 已内置（transcribe.cpp v0.6.0，Metal）", "transcribe-cli is built in (transcribe.cpp v0.6.0, Metal)"))
                    .type(.label)
                    .foregroundColor(voice.cliURL == nil ? Nocturne.caution : Nocturne.faint)
            }
        }
    }

    @ViewBuilder
    private var localModelActions: some View {
        switch voice.modelDownload {
        case .downloading:
            PillButton(title: T("取消", "Cancel"), tint: Nocturne.secondary) {
                voice.cancelModelDownload()
            }
        case .verifying:
            ProgressView().controlSize(.small)
        case .idle, .failed:
            if voice.localModelInstalled {
                PillButton(title: T("删除模型", "Delete model"), tint: Nocturne.secondary) {
                    voice.removeLocalModel()
                }
            } else {
                PillButton(
                    title: T("下载（\(Self.megabytes(voice.localStore.spec.size))）", "Download (\(Self.megabytes(voice.localStore.spec.size)))"),
                    weight: .main
                ) {
                    voice.downloadLocalModel()
                }
            }
        }
    }

    private var localStatusColor: Color {
        switch voice.modelDownload {
        case .failed: return Nocturne.alert
        case .downloading, .verifying: return Nocturne.info
        case .idle: return voice.localModelInstalled ? Nocturne.settled : Nocturne.caution
        }
    }

    private var localStatusText: String {
        switch voice.modelDownload {
        case let .downloading(progress):
            return T("下载中 \(Int(progress * 100))%", "Downloading \(Int(progress * 100))%")
        case .verifying:
            return T("校验中…", "Checking…")
        case let .failed(message):
            return message
        case .idle:
            return voice.localModelInstalled ? T("已就绪", "Ready") : T("未下载，麦克风按钮会跳到这里", "Not downloaded. The microphone button opens this page.")
        }
    }

    private static func megabytes(_ bytes: Int64) -> String {
        "\(Int((Double(bytes) / 1_000_000).rounded())) MB"
    }

    // MARK: Cohere API

    @ViewBuilder
    private var apiCards: some View {
        SectionCard(
            title: "Cohere API Key",
            caption: T("保存在 ~/.agent-pulse/cohere-api-key（仅本人可读）。免费试用 Key：20 次/分钟、1000 次/月", "Kept in ~/.agent-pulse/cohere-api-key, readable only by you. Trial keys allow 20 requests a minute and 1,000 a month.")
        ) {
            HStack(spacing: Space.s) {
                StatusDot(color: voice.hasAPIKey ? Nocturne.settled : Nocturne.caution)
                Text(voice.hasAPIKey ? T("已配置，输入框旁的麦克风可用", "Set. The microphone beside text fields is ready.") : T("未配置，麦克风按钮会跳到这里", "Not set. The microphone button opens this page."))
                    .type(.label, .medium)
                    .foregroundColor(voice.hasAPIKey ? Nocturne.secondary : Nocturne.caution)
                Spacer()
                PillButton(title: T("申请 Key", "Get a key"), weight: .soft) {
                    if let url = URL(string: "https://dashboard.cohere.com/api-keys") {
                        NSWorkspace.shared.open(url)
                    }
                }
                if voice.hasAPIKey {
                    PillButton(title: T("清除", "Remove"), tint: Nocturne.secondary) {
                        voice.saveAPIKey("")
                        keyDraft = ""
                    }
                }
            }
            HStack(spacing: Space.s) {
                SecureField(voice.hasAPIKey ? T("粘贴新的 Key 以替换", "Paste a new key to replace it") : T("粘贴 Cohere API Key", "Paste your Cohere API key"), text: $keyDraft)
                    .textFieldStyle(.plain)
                    .type(.label, design: .monospaced)
                    .foregroundColor(Nocturne.title)
                    .surface(.field(focused: false), inset: Space.s)
                    .onSubmit(saveKey)
                PillButton(title: T("保存", "Save"), weight: .main, tint: Nocturne.info, action: saveKey)
                    .disabled(keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }

        SectionCard(title: T("模型", "Model"), caption: T("走 Cohere API，两个模型请求格式相同；音频会上传到 Cohere", "Uses the Cohere API. Audio is uploaded to Cohere.")) {
            VStack(spacing: Space.xs) {
                ForEach(CohereTranscribeModel.allCases) { model in
                    ChoiceRow(
                        title: model.title,
                        detail: "\(model.rawValue) · \(model.detail)",
                        on: voice.model == model
                    ) { voice.model = model }
                }
            }
        }

    }

    // MARK: Shared

    @ViewBuilder
    private var languageAndMicCards: some View {
        SectionCard(title: T("识别语言", "Spoken language")) {
            VStack(spacing: Space.xs) {
                ForEach(VoiceLanguage.allCases) { language in
                    ChoiceRow(
                        title: language.title,
                        detail: language.detail,
                        on: voice.language == language
                    ) { voice.language = language }
                }
            }
        }

        SectionCard(title: T("麦克风", "Microphone"), caption: T("点输入框旁的麦克风开始录音，再点一次停止并转写，结果填进输入框（不会自动发送）；单次最长 10 分钟", "Click the microphone beside a text field to record, and again to stop. The text goes into the field and is never sent for you. Up to 10 minutes.")) {
            HStack(spacing: Space.s) {
                StatusDot(color: micColor)
                Text(micText)
                    .type(.label, .medium)
                    .foregroundColor(Nocturne.title)
                Spacer()
                switch voice.micPermission {
                case .notDetermined:
                    PillButton(title: T("立即授权", "Allow"), weight: .main, tint: Nocturne.caution) {
                        voice.requestMicPermission()
                    }
                case .denied, .restricted:
                    PillButton(title: T("打开系统设置", "Open System Settings"), weight: .main, tint: Nocturne.caution) {
                        VoiceInputController.openMicrophonePrivacySettings()
                    }
                default:
                    EmptyView()
                }
            }
        }
    }

    private var micColor: Color {
    switch voice.micPermission {
    case .authorized: return Nocturne.settled
    case .notDetermined: return Nocturne.caution
    default: return Nocturne.alert
    }
    }

    private var micText: String {
        switch voice.micPermission {
        case .authorized: return T("已授权", "Allowed")
        case .notDetermined: return T("尚未授权（首次录音时也会询问）", "Not allowed yet (you are asked when you first record)")
        default: return T("已拒绝，需在「系统设置 › 隐私与安全性 › 麦克风」里允许 Agent Pulse", "Denied. Allow Agent Pulse in System Settings › Privacy & Security › Microphone.")
        }
    }

    private func saveKey() {
        let trimmed = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        voice.saveAPIKey(trimmed)
        keyDraft = ""
    }
}

// MARK: - Building blocks

private struct SettingsToggleRow: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(alignment: .center, spacing: Space.m) {
            RowText(title: title, detail: detail)
            Spacer()
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(Nocturne.info)
                .controlSize(.small)
                .pointingHandCursor()
        }
    }
}
