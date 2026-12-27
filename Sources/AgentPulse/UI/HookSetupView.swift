import SwiftUI

struct HookSetupView: View {
    @ObservedObject var hookManager: HookManager

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text(T("配置轻量级全局 Hook：仅在会话回复（Stop）时唤醒 Master 决策，提问等工具只读同步状态、不卡住原生交互。改动前会自动备份原配置。", "Lightweight global hooks. Pulse wakes only when a session stops. Questions and other tools only report status, so they never block the session. Your config is backed up before any change."))
                .type(.label)
                .foregroundColor(Nocturne.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: Space.s) {
                PillButton(title: T("全部安装", "Install all"), weight: .main, wide: true) { hookManager.installAll() }
                PillButton(title: T("全部移除", "Remove all"), wide: true) { hookManager.uninstallAll() }
            }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: Space.s) {
                    ForEach(hookManager.statuses) { item in
                        HookStatusCard(item: item) {
                            hookManager.toggle(agent: item.agent)
                        }
                    }
                }
            }

            if let feedback = hookManager.lastFeedback {
                Text(feedback)
                    .type(.label, design: .monospaced)
                    .foregroundColor(Nocturne.settled)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .surface(.tinted(Nocturne.settled), inset: Space.s, radius: Radius.s)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

}

struct HookStatusCard: View {
    let item: HookManager.AgentHookStatus
    let toggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.s) {
                AgentTagBadge(agent: item.agent)
                Text(item.configPath)
                    .type(.label, design: .monospaced)
                    .foregroundColor(Nocturne.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()

                ActivityPill(label: item.isInstalled ? T("已安装", "Installed") : T("未安装", "Not installed"),
                             color: item.isInstalled ? Nocturne.settled : Nocturne.secondary)
                PillButton(title: item.isInstalled ? T("移除", "Remove") : T("安装", "Install"),
                           weight: item.isInstalled ? .plain : .soft, action: toggle)
                    .fixedSize()
            }

            Text(item.eventsSummary)
                .type(.label, design: .monospaced)
                .foregroundColor(Nocturne.faint)
                .lineLimit(1)

            Text(item.note)
                .type(.label)
                .foregroundColor(Nocturne.secondary)
        }
        .surface(.card, inset: Space.m, radius: Radius.xl)
    }
}
