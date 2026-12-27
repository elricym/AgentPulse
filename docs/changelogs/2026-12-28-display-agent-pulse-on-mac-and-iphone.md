# 在 Mac 和 iPhone 上显示 Agent Pulse

## 问题与目标

让用户在仓库首页、菜单和手机通知中看到同一个产品名。

## 范围与行为

应用显示名使用 Agent Pulse，仓库名使用 AgentPulse。菜单、窗口、权限提示与通知采用带空格的名称。

## 边界与取舍

Swift 模块、可执行文件、构建产物名称及本地数据目录沿用原标识，避免影响脚本和会话识别。

## 验收条件

模拟器产物的 CFBundleDisplayName 为 Agent Pulse，桌面端能正常编译。

## 验证记录

iOS 模拟器无签名构建通过，读取应用 Info.plist 确认显示名为 Agent Pulse。

未验收项包括真机通知和菜单的截断情况。
