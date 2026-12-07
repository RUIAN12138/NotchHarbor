# Notch Harbor 2.14.0 更新说明

## 重点新特性

### 1. Liquid Glass 悬浮 Dock 与刘海↔浮窗拖拽形变
- 全新 Liquid Glass 悬浮 Dock 轨道，支持靠边贴附、自动折叠隐藏与紧凑单任务卡片布局。
- 支持刘海光学工作台与悬浮 Dock 之间的拖拽流畅形变切换（接近吸附预览 + 迟滞防抖 + Esc 取消恢复），并保持展开卡片宽度与高度严丝合缝。
- 新增 **3 步聚光灯交互引导**，首次启用时分步指引核心入口与操作方式。
- `AnimatedIcon` / Morphicons 图标微交互全面统一为极简高对比单色风格，修复图标方向与点击弹簧动效。

### 2. 单色极简原生灵动岛与实时 Agent 进度条
- 原生灵动岛升级为单色极简视觉风格，实时展示 **Agent 当前进度与本轮计时器**（替代静态旧回复），并适配 9 种状态对应的思考微动画。
- 支持多路 Agent（Codex、Antigravity ACP、Gemini、Claude Code、DeepSeek、豆包 CLI）同屏叠加徽标与同工具多会话数字下标切换。
- 修复媒体播放态频谱未随系统音频波动的问题，接入 **CoreAudio FFT 真实音频频谱波形**；完善 AirPods 开盖、Face ID 与系统事件原生灵动岛触发体验。

### 3. 全平台 AI 配额、Token 统计、热力图与会员方案识别
- **Antigravity (AGY)**：直接解析本地 SQLite 会话数据库（`steps.metadata` protobuf `ModelUsage` 与 `gen_metadata` 模型映射），补全近 1 天 / 30 天 / 累计 Token、每日活动热力图与按公开单价估算的成本，并支持 Google AI Pro / Ultra 套餐识别。
- **Gemini**：支持 Chrome 扩展连接 `gemini.google.com/usage` 实时双窗口额度、Gemini CLI OAuth 实时额度与本地会话记录解析，以及与 Antigravity 的额度联动。
- **DeepSeek & Claude**：将 Claude Code 路由至 `api.deepseek.com` 的历史记录（`deepseek-*` 模型）自动从 Claude 中拆分，并与本地 Keychain 查询的 DeepSeek API 实时余额（CNY/USD）及密钥管理控件合并展示；未登录 Claude 时完整渲染配额占位卡片，并支持 5 分钟自动额度轮播切换。
- 重构极简全息 AI 会员卡与 30 天重算周期卡片布局；当本地确实缺少 Token 或模型成本记录时如实展示“暂无数据 / —”。

### 4. 气象、日程、剪贴板与极简设置页全面打磨
- 气象、七日日程岛界面重绘，放大菜单栏 60 秒内存压力曲线与 Apple Silicon 连续低功耗监测卡片。
- 修复剪贴板重复打勾图标、OCR 文本局部复制记录以及仅在重新打开时重置滚动偏移，并强化 `ClipboardHistoryArchive` 资产 SHA-256 完整性校验。
- 重构「设置」面板为图标化精简布局，按当前工作模式隐藏无关配置项，并在空闲岛增加设置快捷入口。

## 工程优化与稳定性提升
- 移除 `HarborFloatingDock.swift` 残留未使用的静态尺寸常量及根目录误建的空文件。
- 同步更新 `test-clipboard-first-press.py`、`test-clipboard-wheel.py`、`test-floating-dock-interaction.py` 与 `test-island-shape.py`（Metal 离线 SDK 编译测试），全套 30 项回归测试 30/30 通过。
