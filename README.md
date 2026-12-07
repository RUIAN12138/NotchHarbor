# Notch Harbor

<p align="center">
  <img src="docs/media/hero-cover.png" alt="Notch Harbor — 把每一次切窗，留在屏幕顶端" width="100%" />
</p>

<p align="center">
  <strong>把每一次切窗，留在屏幕顶端。</strong><br />
  面向 macOS 14+ 的原生光学刘海与 Liquid Glass 浮窗双态工作台 —— 融合 30pt Metal 水滴折射壳体、媒体与 Folia 逐词歌词、跨窗文件架与隔空投送、滚轮局部划选剪贴板、多路 CLI Agent 实时进度监管、全平台 AI 额度/热力图与菜单栏功率监控。
</p>

<p align="center">
  <a href="https://github.com/RUIAN12138/NotchHarbor/releases/latest">下载 Notch Harbor</a>
</p>

## 宣传片

https://github.com/user-attachments/assets/b5057165-52ab-4add-b2e7-3ffe893f935d

---

## 核心特性

1. **SwiftUI + Metal 30pt 水滴折射壳体 (`NotchOpticalSurface.metal`)**
   - 二次凹肩硬件贴合曲线（展开态 `top: 19pt, bottom: 24pt`），顶部黑色吸光肩平滑过渡至底部 30pt 水滴斜角折射边缘与 16 频段 SiriGlass 音频光波，支持与 macOS 原生系统灵动岛自动避让协同。
2. **媒体声光舞台与 Folia 逐词同步歌词**
   - 通过内置 `MediaRemoteAdapter` 自动识别 Apple Music、网易云音乐、QQ 音乐、Spotify 及浏览器播放源，支持封面取色氛围光、Folia 逐词扫光歌词、点击行跳转进度，以及 AirPods 开盖 CoreBluetooth 双环电量动效。
3. **跨窗文件暂存架、一键隔空投送与 Liquid Glass 悬浮 Dock**
   - 从桌面或访达抓起文件移向顶部闭岛，即刻浮现液态玻璃感应光球唤醒文件架；支持多文件暂存、重命名，向左拖入绿色投送区即可直接拉起 `AirDrop` 隔空投送。
   - 支持 **Liquid Glass 悬浮 Dock** 与刘海工作台之间拖拽平滑形变切换，内置 3 步聚光灯交互引导与图标化精简设置页。
4. **滚轮横滑剪贴板与悬停局部划选自动复制**
   - 本机持久化最近 50 条文字、图片与多文件记录（支持 SHA-256 资产校验、置顶与过滤）；悬停长文本自动展开全文预览卡，鼠标拖选任意子串或 OCR 识别文本并移出区域即自动写入系统剪贴板。
5. **多路 CLI Agent 实时进度、原生灵动岛与全平台 AI 额度监控**
   - 同屏聚合 **Codex、Claude Code、Antigravity ACP、Gemini、DeepSeek、豆包 CLI** 等多路本地会话，在单色极简原生灵动岛与展开面板中实时呈现进度、本轮计时器与思维状态动画，支持多会话角标切换及岛内快速回复。
   - 状态弹窗内置极简全息会员卡，统一监控 Codex / Antigravity / Gemini（网页扩展 + OAuth + CLI）/ Claude / DeepSeek（余额 + 分流用量）的额度窗口、1 天/30 天/累计 Token、活动热力图与 Apple Silicon 实时功耗/60 秒内存曲线。
6. **气象预警与七日滚轮日程**
   - 左侧展示实时气温与本地降水/气象台预警，右侧通过七日横向滚轮速览日历会议与提醒事项。

<p align="center">
  <img src="docs/media/storyboard-overview.jpg" alt="Notch Harbor 全场景分镜概览" width="100%" />
</p>

---

## 安装

从 [GitHub Releases](https://github.com/RUIAN12138/NotchHarbor/releases/latest) 下载 通用版 DMG。打开磁盘映像后，可将 Notch Harbor 拖入 Applications，也可双击安装包使用系统安装器。当前发布包未经 Apple 公证。

在「设置 → 外观」选择收起形态、两侧延伸距离、一句或两句同步歌词，以及加大的展开面板。默认完全收起。在「通用」启用两侧小灵动岛后，播放中的封面与音频波形、复制成功回执会复用刘海两侧的空间。系统灵动岛占用该位置时优先显示系统内容。

## 软件更新

2.7.7 起可在「设置 → 关于」手动检查更新，并按设置自动检查。2.7.6 及更早版本需要先手动安装新版。

发布新版本时，使用 `scripts/create-appcast.py APP ZIP` 为更新 ZIP 签名，并将生成的 `appcast.xml` 和 ZIP 一同上传到对应 GitHub Release。签名密钥保存在维护者钥匙串的 `com.notchharbor.app` 账户中，须妥善备份；丢失密钥会影响后续自动更新。

## 本地构建与运行

### 环境要求

- **macOS 14.0+**（SiriGlass 实时音频光谱需 macOS 14.4+）
- **Xcode 16+**（含 Metal 工具链）
- **Node.js 18+ & npm**（用于打包内嵌 Folia 歌词组件）

### 一键构建 Release 应用包

```sh
./scripts/build-local.sh
```

- 构建产物输出至 `.build/xcode/Build/Products/Release/Notch Harbor.app`，不会覆盖或干扰 `/Applications` 中正在运行的正式版本。
- 构建脚本会自动拉取锁定的 Swift Package 与 npm 依赖、预编译离线 CSP 保护的 Folia 歌词视图，并将 `LICENSE` 与 `THIRD_PARTY_LICENSES` 随包嵌入。
- 默认优先挑选钥匙串中的 `Apple Development` 证书签名（无则回退 ad-hoc），也可通过环境变量 `NOTCH_HARBOR_SIGNING_IDENTITY` 指定签名证书；原生灵动岛扩展（macOS 27.3+）需开发者证书签名才会被系统加载。
- 当 Xcode SDK 包含 macOS `ActivityKit` 接口时，`build-local.sh` 会自动生成编译期 shim 并打入 `NotchHarborIslandWidget.appex`（可通过 `NOTCH_HARBOR_NATIVE_ISLAND=0` 跳过）。
- 日常开发调试可直接打开 `NotchHarbor.xcodeproj`。

### macOS 27.3 原生灵动岛扩展（可选开启）

在「设置 → 外观 → macOS 27.3 原生灵动岛扩展」中可由用户自主开启/关闭 **ActivityKit 原生灵动岛扩展**，由原生灵动岛承载 Agent（含思维链摘要、各家头像与思考动画）、音乐、耳机、气象预警和剪贴板回执的闭岛态，点击原生岛即可展开光学工作台并保留文件架、Folia 歌词与局部划选剪贴板。

> **刘海屏开启前提**：macOS 27.3 在非苹果内部构建的刘海屏 MacBook 上默认隐藏或未适配刘海灵动岛，需要让你的 Agent 参考 **DynamicEnabler**（并在恢复模式执行 `csrutil enable --without debug`）完成系统侧刘海灵动岛开启后才会显示在硬件刘海两侧。设置页内提供一键复制给 Agent 的参考指令，详见 [macOS 27.3 原生灵动岛扩展说明](docs/NATIVE_DYNAMIC_ISLAND.md)。

---

## 可选：多路 Agent 状态桥与 MCP 接入

Notch Harbor 默认零侵入运行，不会自动修改任何外部 CLI 配置。如需接入本地 AI 编程助手实时状态，可按需启用：

1. **启动用户级 Activity Bridge 守护进程**：
   ```sh
   python3 scripts/install-activity-bridge.py
   ```
2. **安装 Gemini / Antigravity 钩子（可选）**：
   ```sh
   python3 scripts/install-antigravity-hook.py
   ```
3. **stdio MCP 接入（可选）**：
   将 `/usr/bin/python3` 作为命令、仓库内 `scripts/notch-harbor-mcp.py` 的绝对路径作为参数接入任意支持 MCP 的客户端，即可调用 `notch_harbor_status`、`set_agent_activity` 与 `set_doubao_activity`。详见 [活动来源与可选 Agent 接入说明](docs/ACTIVITY_SOURCES.md)。

---

## 目录结构

- `boringNotch/` — 主应用 SwiftUI 视图、模型、设置面板、`NotchOpticalSurface.metal` 着色器与交互引导。
- `NotchHarborIslandWidget/` — macOS 27.3 官方 ActivityKit / WidgetKit 原生灵动岛扩展。
- `BoringNotchXPCHelper/` — 辅助功能与 SMC 功耗读取 XPC 服务。
- `mediaremote-adapter/` — 系统媒体控制桥与运行时探测组件。
- `THIRD_PARTY/` — 锁定的第三方组件源码、补丁说明与原始许可文件。
- `scripts/` — 本地构建脚本、可选 Agent 桥接器、MCP 服务端、Gemini 网页额度扩展及 30 项自动化回归测试。

---

## 自动化回归测试

仓库内置针对光学几何、Metal 着色器、系统灵动岛避让、剪贴板、文件拖拽、歌词匹配、功耗遥测的回归测试套件：

```sh
for t in scripts/test-*.py; do
  python3 "$t"
done
```

---

## 开源许可与致谢

Notch Harbor 派生自 [The Bored Team / boring.notch](https://github.com/TheBoredTeam/boring.notch)，遵循 [GPL-3.0](LICENSE) 开源许可发布。

项目中使用的第三方开源组件（包括 MediaRemoteAdapter、Calendr、DynamicNotchKit、NotchDrop、SiriGlass、Maccy、Shima、apple-ble、Folia、Lucide、PowerFlow、AgentNotch、useAnimations 等）均保留完整署名与许可证，详见 [THIRD_PARTY_LICENSES](THIRD_PARTY_LICENSES) 与 [`THIRD_PARTY/`](THIRD_PARTY)。
