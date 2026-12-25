<p align="center">
  <img src="boringNotch/Assets.xcassets/AppIcon.appiconset/notch-stage-icon2%2013.png" alt="" width="96" height="96">
</p>

<h1 align="center">Notch Harbor</h1>

<p align="center">
  <strong>把 Mac 的刘海和屏幕边缘变成随手可用的工作台。</strong><br>
  看一眼 Agent 在等什么，拖走刚才的文件，跟上正在唱的那句歌词。
</p>

<p align="center">
  <a href="https://github.com/RUIAN12138/NotchHarbor/releases/download/v2.22.0/Notch-Harbor-2.22.0-arm64.dmg"><strong>下载 Mac 版 · Apple 芯片</strong></a>
  　·　<a href="https://github.com/RUIAN12138/NotchHarbor/releases/latest">最新发布</a>
  　·　<a href="#从源码构建">从源码构建</a>
</p>

<p align="center">
  <a href="#两种打开方式">刘海与侧边栏</a> ·
  <a href="#接住-agent-的下一步">Agent</a> ·
  <a href="#五个常用页面">五个页面</a> ·
  <a href="#菜单栏的四个页面">菜单栏</a> ·
  <a href="#数据与权限">数据与权限</a>
</p>

## 宣传片

https://github.com/user-attachments/assets/355fbeb6-4937-4914-a0c7-393474bbc27c

**《初光》 · 90 秒**　从一条消息到一张封面。片中使用演示会话、模拟读数和模拟人像。

## 安装

[v2.22.0 的安装包](https://github.com/RUIAN12138/NotchHarbor/releases/tag/v2.22.0) 适用于搭载 Apple 芯片、运行 macOS 14 或更高版本的 Mac。打开 DMG，将 **Notch Harbor** 拖入「应用程序」，或双击其中的 `Install Notch Harbor.pkg`。当前发布包未经 Apple 公证。

启动后点击菜单栏图标，在「总览」切换刘海和边缘浮窗。已经安装旧版的用户可以在「设置 → 关于 → 检查更新」升级。开启自动检查后，应用默认每 6 小时检查一次。

## 两种打开方式

**用刘海。** 把指针移到屏幕顶部中央，面板从刘海向下展开。可以固定面板，也可以选择完全收起、刘海或灵动岛三种收起形态。打开两侧小岛后，专辑封面、音乐波形和复制回执会出现在刘海两边。

**用侧边栏。** 把工作台拖到屏幕边缘。悬停图标先看内容，点开再操作。边缘浮窗支持四边吸附和闲置贴边隐藏，外接显示器也能用。想换回来，把它拖回屏幕顶部的刘海位置。

<p align="center">
  <img src="docs/media/first-light/edge-preview.webp" alt="从屏幕右缘呼出液态玻璃侧边栏，悬停预览音乐，再展开文件架" width="800">
</p>

在「设置 → 外观与形态」实时预览液态玻璃、上黑下透或经典纯黑。玻璃可以跟随系统切换深浅色，也能单独调节通透度。SwiftUI 与 Metal 共同绘制轮廓、边缘折射和随音乐变化的光带。

### 系统原生灵动岛

使用边缘浮窗时，可以把屏幕顶部留给系统。兼容环境下，Notch Harbor 通过 ActivityKit 向系统提交 Agent 进度、审批提醒、天气预警和日程提醒。接入的 Agent 提供公开步骤时，岛上会显示正在读取的文件、运行的测试等具体操作。系统负责实时活动的排布。点开相应活动，可以回到任务或页面。

首次切换到边缘浮窗时可以选择是否启用原生灵动岛扩展，稍后也能在「设置 → 外观与形态」中调整。该功能需要 **macOS 27.3 或更高版本**、兼容的系统环境和已签名的扩展。部分刘海屏 Mac 还依赖独立项目 [DynamicEnabler](https://github.com/ljmng7/DynamicEnabler)，它会改动运行中的系统进程，使用前请评估风险。普通刘海、侧边栏和菜单栏可以独立使用。

## 接住 Agent 的下一步

写代码时，先看哪个会话需要你。悬停会话预览最近的对话，点开看 Markdown 正文和正在执行的步骤。多条任务并行时，待审批标记跟着对应的会话走。

<p align="center">
  <img src="docs/media/first-light/agent-preview.webp" alt="演示会话请求写入封面文件，核对后只允许本次，再从完成通知返回会话" width="800">
</p>

- **需要确认时**，先核对命令、文件改动或权限范围。支持回传的请求可以在岛内选择「仅允许这次」或「拒绝」。只提供状态通知的请求，回到原会话处理。
- **任务完成时**，查看简短结果，直接打字、听写，或选一条快捷回复。支持直回的会话会把消息送回原任务。快捷回复可以使用默认建议、自定义短句或自行配置的 API，最多三项。
- **戴着耳机时**，支持头部运动的 AirPods 可以先在设置里做动作测试，再用转头选择、点头确认快捷回复。

<details>
<summary><strong>哪些 Agent 能接入？</strong></summary>

| 来源 | 可以做什么 |
| --- | --- |
| Codex | 查看任务进度和会话。受信任的权限钩子或已连接的 App Server 可以回传适用请求的批复。 |
| Claude Code | 接收权限请求提醒。配置交互式钩子后，可处理支持的 Bash 审批。 |
| Gemini CLI | 通过钩子接收工具权限提醒，在原会话确认。 |
| Antigravity、豆包 CLI | 通过适配器或 MCP 上报状态。会话读取和回复取决于接入方式。 |
| 其他 MCP 客户端 | 通过标准输入输出上报工作、待确认、完成或清除状态。 |

MCP 状态上报不会自动获得聊天记录或审批权。支持的请求类型、安装与停用方法见 [Agent 接入说明](https://github.com/RUIAN12138/NotchHarbor/blob/v2.22.0/docs/ACTIVITY_SOURCES.md)。

</details>

## 五个常用页面

| 页面 | 试一试 |
| --- | --- |
| 音乐 | 切换播放源、拖动进度条，选择单行或双行歌词。用 Folia 逐词高亮跟唱，或把桌面歌词拖到喜欢的位置，调整字号、颜色和时差。耳机连接时还能查看电量。 |
| 文件架 | 从访达拖来几份文件，先暂存、改名，再拖进目标应用。需要发给附近设备时，直接放进隔空投送区。 |
| 剪贴板 | 从最近的文字、图片和文件中挑一条复制或拖出。悬停图片识别文字和链接，划选几个词，就能只复制选中内容。 |
| Agent | 按会话查看进度、待办和结果。悬停看摘要，展开后阅读对话、回复或处理支持的审批。 |
| 日历与天气 | 滑动七日日期栏，查看今天和明天的安排。可提前一天、半小时或十分钟提醒。天气只在有预警时主动弹出。 |

## 菜单栏的四个页面

点击菜单栏图标打开，再点一次或点击面板外即可收起。

| 总览 | 额度 |
| :--- | :--- |
| ![总览里的工作台形态、Agent 额度和硬件读数](docs/media/first-light/overview.webp) | ![翻开不同服务的 AI 会员卡，查看套餐与用量](docs/media/first-light/quota.webp) |
| 切换刘海和边缘浮窗，同时查看常用 Agent 的剩余额度、电源状态与硬件负载。 | 翻开 **AI 会员卡** 查看方案、用量和重置时间。切换 Codex、Antigravity、Gemini、Claude 和 DeepSeek，查看 Token 活动和费用估算。API 余额与本月用量分开显示。 |
| **功率** | **面容** |
| ![沿 60 秒功率曲线查看读数和部件功耗](docs/media/first-light/power.webp) | ![用模拟人像演示面容录入、匹配与锁屏解锁设置](docs/media/first-light/glance.webp) |
| 查看充电器输入、电池充放电与整机功率。沿 60 秒曲线回看峰值，切换 CPU、GPU、温度和内存，找出占用较高的应用。 | 在本机录入面容，预览匹配结果。锁屏人脸解锁单独启用，需要摄像头、登录凭据和相应授权。 |

额度窗口和套餐数据因服务而异。手动选择的方案仅作展示，Token 费用估算与实际账单可能不同。功率和温度读数取决于机器提供的传感器，应用耗电分布为估算。

## 数据与权限

- **剪贴板和文件**　剪贴板历史保存在本机，重启后仍可读取。图片文字识别在本地完成。文件架中的重命名会改动原文件。
- **日历、天气和音乐**　日程使用系统日历授权。天气和在线歌词查询需要网络。部分音频可视化功能需要系统音频采集权限。
- **Agent 和额度**　会话数据来自已接入的本地客户端或桥接服务。查询在线额度、使用 API 生成回复时，会向相应服务发出请求。只为需要的客户端开启接入。
- **面容解锁**　这是应用提供的可选功能，与 Apple Face ID 不同。面容模板和配置的 Mac 登录密码在本机加密保存。请在了解风险后再开启。

## 从源码构建

以下命令使用与发行包对应的 [v2.22.0 源码](https://github.com/RUIAN12138/NotchHarbor/tree/v2.22.0)。准备好 Xcode、Node.js 18 或更高版本和 npm，首次构建需要下载依赖。

```sh
git clone --branch v2.22.0 --depth 1 https://github.com/RUIAN12138/NotchHarbor.git
cd NotchHarbor
./scripts/build-local.sh
open ".build/xcode/Build/Products/Release/Notch Harbor.app"
```

构建脚本将应用放在项目的 `.build` 中。已安装的版本会保留。原生实时活动扩展还需要兼容的 SDK 和签名，可用 `NOTCH_HARBOR_NATIVE_ISLAND=0 ./scripts/build-local.sh` 跳过扩展。

<details>
<summary><strong>接入本地 Agent 与 MCP</strong></summary>

需要桥接服务时，在源码目录运行下方命令。安装器会向当前用户注册登录任务，移动源码目录后需要重新注册。

```sh
python3 scripts/install-activity-bridge.py
```

如果已经单独安装过状态桥，应用内升级会保留原来的脚本。要使用 2.22.0 的长会话修复，请在原先注册状态桥的目录更新 [activity-bridge.py](https://github.com/RUIAN12138/NotchHarbor/blob/v2.22.0/scripts/activity-bridge.py) 和 [agent_progress.py](https://github.com/RUIAN12138/NotchHarbor/blob/v2.22.0/scripts/agent_progress.py)。

在支持 stdio MCP 的客户端里，将命令设为 `/usr/bin/python3`，参数填入 `scripts/notch-harbor-mcp.py` 的绝对路径。用 `notch_harbor_status` 检查连接，`set_agent_activity` 上报状态，豆包 CLI 也可使用 `set_doubao_activity`。详见 [活动来源、钩子和回传条件](https://github.com/RUIAN12138/NotchHarbor/blob/v2.22.0/docs/ACTIVITY_SOURCES.md)。

</details>

<details>
<summary><strong>项目结构与回归测试</strong></summary>

- `boringNotch/` 包含主应用、菜单栏、浮窗与 Metal 着色器。`NotchHarborIslandWidget/` 提供可选的实时活动扩展。
- `BoringNotchXPCHelper/` 提供辅助服务，`mediaremote-adapter/` 连接系统媒体信息。
- `scripts/` 包含构建、接入和回归测试脚本。以下为常用检查，设备交互仍需在 Mac 上验证。

```sh
export PYTHONPATH=scripts
python3 scripts/test-activity-bridge.py
python3 scripts/test-agent-progress.py
python3 scripts/test-agent-usage.py
python3 scripts/test-calendar-playback.py
```

</details>

## 开源许可与致谢

Notch Harbor 派生自 [The Bored Team 的 boring.notch](https://github.com/TheBoredTeam/boring.notch)，按 [GPL-3.0](LICENSE) 发布。

感谢 [Folia](https://github.com/chthollyphile/folia-major)、[Lucide](https://github.com/lucide-icons/lucide)、MediaRemoteAdapter、Calendr、DynamicNotchKit、NotchDrop、Maccy、Shima、apple-ble、PowerFlow、AgentNotch、CodexBar 等项目。各组件的作者、使用方式和许可见 [第三方许可清单](https://github.com/RUIAN12138/NotchHarbor/blob/v2.22.0/THIRD_PARTY_LICENSES) 与 [第三方源码和声明](https://github.com/RUIAN12138/NotchHarbor/tree/v2.22.0/THIRD_PARTY)。
