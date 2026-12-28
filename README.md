# Agent Pulse

在 Mac 刘海区查看 Claude Code、Codex 和 Antigravity 的进度。遇到需要判断的问题，可以直接回复，也可以在 iPhone 上继续。

Monitor coding agents from the Mac notch, reply in place, and handle decisions from your iPhone.

![Agent Pulse 从 Mac 刘海展开，暂缓第一条提问，回复第二条并查看送达回执](docs/media/agent-pulse.gif)

*演示使用虚构会话。第一条留待稍后处理，第二条回复「先修好让我看」。回执确认消息已送达，任务结果由原会话报告。*

[移动端安装与验收](Mobile/README.md) · [更新日志](docs/changelogs/README.md) · [决策记录](DECISIONS.md)

[数据与隐私](PRIVACY.md) · [安全反馈](SECURITY.md) · [MIT 许可](LICENSE) · [第三方组件](THIRD_PARTY_NOTICES.md)

## 快速开始

需要 macOS 14+ 和 Swift 6 工具链。先安装并登录你要使用的 Agent CLI。运行 `swift test` 检查环境，使用 `swift build -c release` 编译桌面程序。完整打包使用下方的 make 命令，本地语音和手机组件分别依赖 CMake 和 Go。首次使用请先阅读隐私说明，建议在示例项目中选择 L0。

## 原生会话

打开灵动岛总控台的「会话」页，点一条会话或「新会话」，也可以右键菜单栏图标选择「原生会话…」。选择本机项目和 Codex 或 Claude，发起对话，也可以搜索已有原生会话并续聊。切换客户端前先等上一轮完成并释放会话。窗口会读取其他客户端新增的消息。Codex 使用只读沙箱，Claude 禁用工具。例外：终端里打开的 Codex 会话由原会话执行回复，沿用它的权限，窗口会在发送前说明。手机需启用 [desktop 联动](Mobile/README.md)。

在「设置 → 自动化 → 回复投递方式」选择「后台直送」，可从决策卡直接回复原会话，不切换窗口或改写剪贴板。Codex 和 Claude Code 沿用上面的限制。已识别的 T3 Code 线程通过 T3 官方 CLI 投递，沿用该线程原有权限，忙时可以排队。宿主原生提问和工具授权仍在原客户端处理。

## 核心特性

1. **一条一直保留的 Pulse 对话（只盯回复与提问）**
   - 仅监听每个 session 的**回复（`Stop` / `agent-turn-complete`）**与**提问（`AskUserQuestion`）**及报错中止，零工具过程打扰；
   - 「会话」页第一行固定是 Pulse。所有会话的动态、你的选择和你们的对话都在这一条里。对话不会重开，换天、重启、换模型都接着聊；
   - 直接问 Pulse 哪些事还没定、某个会话说了什么。它会查所有未归档的会话，要替你发消息时先给你看原文；
   - 全部复用本机已登录 CLI（零额外 API Key），内置 `AGENT_PULSE_MASTER=1` 防递归护栏。
2. **灵动岛直接操作卡片与多通道回复**
   - 会话停下时，灵动岛 Peek 卡片先弹出原文，Pulse 随后在原位补上 1 句话提炼与一键操作胶囊（含 ★ 推荐项）；
   - 回复按设置走「切窗发送」「后台直送」或「静默 Hook」投递（静默 Hook 挂起窗口最长 580 秒；切窗与后台直送在 L2+ 时保留最长 42 秒窗口供 Pulse 自动续推，人工回复直接投递到原会话）。
3. **5 档隐形自动化滑块（L0 ~ L4）**
   - 顶栏低调胶囊随时点击微调：**L0 纯参谋 / L1 静默放行 / L2 推进简单活（默认）/ L3 主控调度（自动调其他 Agent 协作）/ L4 全权托管**；
   - 权限范围内自动推进并在决策流记 1 行紧凑记录（支持一键 `以后问我`），超出权限或涉及外部副作用时自动转为直接操作选项卡片。
4. **Inbox、冲突提示与精准切窗**
   - 待确认、进行中和按天排列的历史都收在 Inbox，最新的在前，两个 Agent 同时改同一分支时会在这里提示；
   - 自动将散落会话与 Git 分支折叠为 **Project → Workstream**（持久化到 `~/.agent-pulse/master.db` 与 `BOARD.md`）；
   - 原生 `AXUIElement` 精准切窗与切标签，支持 `Antigravity`、`Claude`、`Codex`、`Cursor`、`T3 Code`、`Ghostty`、`Warp`、`iTerm2`、`Terminal`、`tmux`。
5. **语音输入（可选）**
   - 点击麦克风开始录音，再点一次转写，确认后手动发送。默认使用本机引擎，可在「设置 › 语音输入」切换，手机上的录音也用这里的设置转写。

## 构建与运行

```bash
make package  # 打包 release 版到 dist/AgentPulse.app
make restart  # 重新打包，等待旧进程退出后启动新版
```
