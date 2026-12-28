# 重写公开仓库面向用户的英文主 README 并附中文版

## 问题与目标

旧版 [README.md](../../README.md) 虽已在顶部嵌入演示动图与隐私/许可链接，但主体仍沿用内部开发笔记结构：正文直接进入原生会话权限例外、Hook 事件名（`Stop`、`agent-turn-complete`）、挂起秒数与 `AXUIElement` 等实现细节，缺少产品动机（motivation）、清晰的用户场景介绍与分步上手说明，且主体仅有中文，不利于开源仓库的首次访问者快速了解产品价值。

目标是将公开仓库 `README.md` 重写为面向用户的英文产品主页，并配套提供中文版 [README.zh-CN.md](../../README.zh-CN.md)，保留演示动图、产品显示名 **Agent Pulse** 以及隐私/安全/许可入口，同时让所有能力描述与公开仓库当前实现严格对齐。

## 范围与行为

- 重写 [README.md](../../README.md)（英文主版）并新增 [README.zh-CN.md](../../README.zh-CN.md)（中文配套版），两者顶部互链：
  - 保留产品名 **Agent Pulse** 与首屏演示 GIF（`docs/media/agent-pulse.gif`），沿用[首屏演示约定](2026-12-28-preview-decisions-in-readme.md)写明虚构会话、暂缓与回复动作及回执边界。
  - 新增 Why Agent Pulse / 为什么需要 Agent Pulse，说明多 Agent 并行下的注意力痛点与三条产品原则。
  - 按用户视角重组核心功能：Mac 刘海区总控台与精准切窗、一次只做一个决定的决策队列与键盘快捷键、永不重开的 Pulse 对话、Inbox 与分支冲突提醒、原生会话续聊、本机与手机统一语音输入。
  - 用表格说明 L0–L4 自动化档位；强调复用本机已登录 CLI（零额外 API Key）、`~/.agent-pulse/` 纯文本本地文件与中英双语界面。
  - 完善快速开始：保留 macOS 14+ / Swift 6 要求、`swift test` / `make package` / `make restart`、阅读 `PRIVACY.md` 并从 L0 试用的提示，并补充首次启动 3 步配置。
  - 保留 `PRIVACY.md`、`SECURITY.md`、`LICENSE`、`THIRD_PARTY_NOTICES.md`、`Mobile/README.md`、`DECISIONS.md`、`docs/changelogs/README.md` 与 `AGENTS.md` 的链接。
- 不在本次范围：不修改 `docs/media/agent-pulse.gif`、`PRIVACY.md`、`Mobile/README.md` 或任何代码文件，也不修改共享索引 `docs/changelogs/README.md`。

## 边界与取舍

- **英文优先并保留中文配套版**：开源主页以英文 `README.md` 为默认入口，顶部提供 `README.zh-CN.md` 切换；仓库内尚未英文化的辅助文档在英文版链接处标注 `*(Chinese)*`。
- **面向用户但不弱化隐私与权限说明**：移出内部实现参数（如挂起秒数、环境变量名、数据库文件名），保留对用户安全有直接影响的边界（Codex 终端会话与 T3 Code 沿用原权限、原生审批不拦截、后台直送失败不盲发）及 [PRIVACY.md](../../PRIVACY.md) 入口。
- 延续[产品名显示](2026-12-28-display-agent-pulse-on-mac-and-iphone.md)与[首页演示](2026-12-28-preview-decisions-in-readme.md)约定，不取代已有长期决策。

## 验收条件

- 访问公开仓库主页能在首屏看到英文简介、循环演示动图（含准确替代文字与边界说明）和中文版入口。
- 读者可在 1 分钟内理解 Agent Pulse 解决的痛点、核心功能、L0–L4 档位与首次启动步骤。
- `README.md`、`README.zh-CN.md` 与本 Change Log 中的所有站内相对链接、图片路径与目录锚点均有效。
- 未改动 `docs/changelogs/README.md` 或其他 Change Log。

## 验证记录

- 核对公开仓库 `elricym/AgentPulse` 的文件清单、已有 `2026-12-28-*` Change Log、`PRIVACY.md` 与 `Mobile/README.md`，确认未引入公开仓库尚未包含的功能或失效路径。
- 运行脚本验证 `README.md`、`README.zh-CN.md` 与本 Change Log 内所有相对链接、图片路径及标题锚点均存在且匹配。

未验收：

- 未在 GitHub 网页端实际渲染预览 GIF 与英文/中文排版。
