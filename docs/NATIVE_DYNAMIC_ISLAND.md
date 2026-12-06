# macOS 27.3 原生灵动岛扩展（ActivityKit / WidgetKit）

Notch Harbor 支持以 **「原生灵动岛轻量前台 + 光学工作台按需展开」** 双模方式运行在 macOS 27.3+ 上：

- **可由用户自主决定**：在「设置 → 外观 → macOS 27.3 原生灵动岛扩展」中自由开关（默认关闭）。
- **原生上岛内容**：Agent 实时状态 / 审批提醒 / 思维链摘要 / 各家官方头像与思考动画、正在播放音乐、AirPods 耳机电量、气象台预警、临近日程与剪贴板复制回执；点击原生灵动岛即可通过 `notchharbor://` 直达工作台对应标签页。
- **保留核心光学工作台**：30pt Metal 水滴折射壳体、16 频段 SiriGlass 音频光波、Folia 逐词歌词、跨窗文件暂存架 & AirDrop、悬停局部划选自动复制与完整代码 diff 审批均完整保留；开启「上岛时隐藏自绘闭岛翼展与分岛」后，闭岛态不再与系统灵动岛互相遮挡或高频轮询 AX 树。

## 刘海屏开启前提：需要用你的 Agent 参考 DynamicEnabler

macOS 27.3 系统虽然自带 `ActivityKit.framework` 与 `MenuBarAgent` 灵动岛渲染路径，但在**非苹果内部构建的刘海屏 MacBook** 上默认处于隐藏或未按物理刘海宽度适配的状态。

如果你希望在刘海屏 MacBook 的硬件刘海两侧正常看到原生灵动岛：

1. 在恢复模式（Recovery）终端放开调试限制（其余 SIP 保护保持开启）：
   ```sh
   csrutil enable --without debug
   ```
2. 让你的 AI Agent 参考 **DynamicEnabler** 项目（修复 `MenuBarAgent` 的 `EmulateCenterHUD` / `ShowSoftwareNotch` 与物理刘海几何矩形、展开面板宽度适配），完成系统侧刘海灵动岛开启。
3. 回到 Notch Harbor「设置 → 外观 → macOS 27.3 原生灵动岛扩展」打开开关即可（设置页内置了一键复制给 Agent 的参考指令）。

> 说明：如果没有运行 DynamicEnabler 或系统未开启刘海灵动岛，你仍然可以关闭该开关，继续使用 Notch Harbor 原生的自绘闭岛与全部展开工作台功能。

## 构建注意事项

- 运行 `./scripts/build-local.sh` 时，若当前 Xcode SDK 包含 macOS `ActivityKit` 模块，会自动生成 SDKShim 并将 `NotchHarborIslandWidget.appex` 打包进 `Notch Harbor.app/Contents/PlugIns/`。
- 如需强制跳过原生灵动岛扩展构建，可设置 `NOTCH_HARBOR_NATIVE_ISLAND=0`。
- macOS 27.3 的 `amfid` 要求 WidgetKit 扩展使用**开发者证书**签名（`Apple Development` 或 `Developer ID`），不能仅使用 ad-hoc (`-`) 签名；`build-local.sh` 会自动挑选本机可用的 `Apple Development` 证书，或通过 `NOTCH_HARBOR_SIGNING_IDENTITY` 指定。
