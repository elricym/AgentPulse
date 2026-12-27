# AgentPulse Mobile

[更新日志](../docs/changelogs/README.md) · [产品与技术决策](../DECISIONS.md)

**Mac 上最简单的方式**：运行 `make package` 并打开 `dist/AgentPulse.app`，点灵动岛总控台右上角的手机按钮，登录与手机相同的 Tailscale 账号。窗口会显示账号和手机的连接状态。下面的命令行方式用于 Linux、只提供单个项目或开发调试。

只需要在指定项目里运行 Codex 时选 `server`。需要在 Mac 上新建、接续 Codex 或 Claude Code 原生会话，或处理桌面已有问题时选 `desktop`。两种模式任选一种，分别对应下面的第 2、3 步。

需要 Apple Silicon、Xcode 26 或更高版本、XcodeGen、可获取 Go 1.27.4 工具链的 Go 和已登录的 Codex CLI。要使用 Claude，还需在 Mac 上安装并登录 Claude Code CLI。手机最低 iOS 26。在仓库根目录运行下面的命令。

## 使用

1. `bash Mobile/pulse.sh prepare` 编译模拟器和真机的内置 Tailscale 库并生成 `Mobile/Pulse.xcodeproj`。在 Xcode 选择 Pulse 和设备。模拟器无需签名。真机请先在终端设置 `export PULSE_TEAM_ID=你的团队编号 PULSE_BUNDLE_ID=你注册的应用标识`，再运行 prepare。Xcode 需登录该团队账号。
2. 启动独立任务接收器 `bash Mobile/pulse.sh server /absolute/project /another/project`。目录必须存在且名称唯一。Linux 也可以运行 `go -C Mobile/Network build -o pulsed ./daemon`，然后运行 `Mobile/Network/pulsed -project /absolute/project`。
3. 要同步 Mac 桌面已有会话，先退出旧 AgentPulse 实例，再用 `bash Mobile/pulse.sh desktop /absolute/project` 启动联动版。这个入口启动 Swift 可执行文件，原窗口回注可能需要重新授权辅助功能。两种接收器共用状态目录，默认只启动一种。
4. `server` 首次启动会在终端输出 Tailscale 登录 URL，`desktop` 在「连接手机」窗口登录。手机点击登录。两端选择同一 Tailscale 用户和同一个 tailnet，可使用 Google 身份。组织如要求设备批准，需先批准两台新节点。ACL 需允许手机到接收器 TCP 48761。无需系统 Tailscale 客户端。不要分享登录 URL。
5. 在手机点加号，选设备和项目，发送任务。Codex 运行于只读沙箱，最长 15 分钟。完成后可在回复栏继续同一线程。语音录好后由会话所在的 Mac 转写，使用 Mac「设置 › 语音输入」选定的引擎和语言。如果选的是 Cohere API，录音会上传给 Cohere。Mac 不能转写时改用 Apple 语音识别，可能联网。文字接在回复框已有内容后面，由你手动发送。更新后 Mac 和手机两端都要重新安装。

## 上传到 TestFlight

1. 首次上传前，在 [App Store Connect](https://appstoreconnect.apple.com/apps) 新建 App，平台选 iOS，Bundle ID 选与环境变量 `PULSE_BUNDLE_ID` 一致的标识。
2. 运行 `bash Mobile/pulse.sh testflight`，编译、签名并上传。发布新版本时先改 `Mobile/project.yml` 里的 `MARKETING_VERSION`。
3. Apple 处理完构建后，在 App Store Connect 的 TestFlight 页回答出口合规问题，把自己加入内部测试组，再用手机上的 TestFlight 安装。

## 权限和限制

手机和接收器各自运行 tsnet。接收器只监听 tailnet，并按 WhoIs 的同一用户 ID 放行未打标签的设备。**同一用户的其他设备也可能访问**。请用 tailnet ACL 限制可访问节点，在 Tailscale 管理台撤销遗失设备。不会为系统其他流量建立 VPN。新任务限制在接收器配置的项目入口，Codex 的只读模式仍可读取本地文件。**回复 Mac 终端里打开的 Codex 会话时，沿用那条会话的权限，可能修改文件或执行命令**，回复栏上方会显示说明。原生会话的新建与续聊限定在手机可用的项目内，从界面开启时是 Mac 正在跟踪的全部项目，用 `desktop` 命令启动时只有指定的那个，接收器会校验路径和请求 ID，桌面会校验会话版本。桌面模式还会显示原有的待拍板和宿主窗口回复，这些操作沿用桌面权限，可能涉及项目列表之外的会话。停止接收器可停止新请求。

接收器把节点状态、历史和请求 ID 保存在 `~/.agent-pulse/mobile`。手机使用禁止备份的 Application Support 目录。前台每 3 秒拉取一次。约 20 秒没有连上 Tailscale 时会自动重建连接，也可以在「设备」页点「重新连接」。Inbox 和「会话」按设备和会话合并，「决策」展示桌面仍开放的卡片和临时 gate。桌面已过期的卡片不会复活。桌面传输上限为最近 100 条历史卡和 60 个活跃或最近的普通会话。联动项目另传最多 30 个原生会话，附带每个会话最近 30 条、合计最多 100 条历史轮次。单条原生提问最多展示 1000 字符，正文最多 12000 字符，完整记录请在 Mac 查看。待拍板的卡片可以在回复框左侧把发送对象换成 Pulse，只提问，不向会话发送内容。Mac 上的 AgentPulse 太旧时，这一项不可选。「会话」页最上面的 Pulse 是和 Mac 共用的同一条对话，显示最近 40 条，Pulse 写给会话的消息要点「发送」才发出。「忽略本次提醒」和「15 分钟后提醒」会把事项移到「稍后」，可从「全部事项」取回，仅在手机生效，没有 APNs 后台同步。桌面接受回复请求不保证外部宿主成功注入，请核对原窗口。

## 验收

### 真机检查

1. 两端登录后，在「设备」确认能看到对应接收器。若列表为空，先核对用户、tailnet、节点审批与 TCP 48761 的访问策略。
2. 在联动版分别选 Codex 和 Claude，发送「只回答 17 加 25 的结果」，收到 42 后在原回复框追问「再加 8」。应收到 50，这条会话在「会话」页只占一行，历史能看到两轮。再从 Mac 原生客户端续聊，确认手机刷新后收到新回复。
3. 桌面联动模式下，在 Mac 原窗口处理一个待拍板问题。等手机前台同步后，检查「决策」移除该项、Inbox 保留这条记录。另选一条无副作用的回复：点选项后先核对完整内容，点「取消」确认没有发出，再次打开并点「发送」。手机应依次显示发送进度和「已送到会话」，再到原窗口检查是否实际送达。
4. 点麦克风说一句中英混合的话并停止，检查文字可编辑且未自动发送。改几个字后再录一句，检查原有文字还在。在 Mac 上退出 AgentPulse 后再录一句，检查改用 Apple 语音并说明原因。点时钟把一件事放到「稍后」，检查可以撤销、本机通知权限正常，且桌面仍显示待拍板。

### 自动化验收

`bash Mobile/pulse.sh verify` 会在临时目录中打包独立的调试版 AgentPulse.app，启动本机隔离的测试控制器、DERP 和 iOS 模拟器。测试包括一张演示决策卡、两种原生 Agent 各两轮真实对话与历史核对，一次 Codex 停止操作，以及翻页、草稿、稍后和发送失败的检查。会消耗模型额度并在原生历史中留下测试会话。Codex 测试沿用当前配置，可用 `PULSE_NATIVE_CODEX_MODEL` 指定本机支持的模型。可用 `PULSE_ONLY_TEST=testNativeCodex`、`testNativeClaude`、`testStopCodex`、`testDecision`、`testQueue`、`testEnglish`、`testOutcomes`、`testAsk`、`testInbox`、`testPulse`、`testReconnect`、`testVoice`、`testVoiceWithoutMac` 或 `testProjectStaysWhileWriting` 单独运行对应检查。终端给出 xcresult 与截图位置。其他模拟器可设置 `DESTINATION='platform=iOS Simulator,name=iPhone 17'`。测试控制器为两端分配同一用户，不走公网 OAuth。仅调试版模拟器读取 `PULSE_LAB_URL` 和 `PULSE_LAB_VOICE`。两项语音测试用 `say` 合成的录音代替麦克风，`testVoice` 需要先在 Mac 设置里下载本机模型。`testRealAccount` 使用模拟器中已登录的真实账号和正在使用的 AgentPulse，默认跳过，只有把 `PULSE_LAB_EXPECTED` 设为 `account:<项目名>` 才会运行。`go -C Mobile/Network test ./daemon` 验证身份判断、目录拒绝和重放拒绝。


已有独立实验目录时，可用 `bash Mobile/pulse.sh readback /absolute/lab/project '最新回复|早先回复'` 从模拟器只读核对其他客户端创建的会话。只填写实验用短文本，按新到旧列出每一轮完整回复。该模式只运行回读测试，不发消息或停止任务。测试参数、界面截图和历史可能进入本地验收日志，请勿使用私人对话。
