# 更新日志

本项目所有值得注意的变更都会记录在此文件。

格式遵循 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，
版本号遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

## [未发布]

### 新增

- **窗口选择器缩略图**：ScreenCaptureKit 异步抓图（320px，按 windowID 缓存），卡片显示窗口画面 + App 图标角标；
  最小化窗口沿用上次缓存，无图退回图标。需「屏幕录制」权限。（`UI/WindowThumbnails.swift`）
- **窗口级 MRU**：`WindowMRU` 用 AXObserver 监听各 App 焦点/主窗口变化，选择器与 `window_cycle global`
  按真实最近使用排序（z 序兜底）；选择器条目**按 App 分组**（App 间按最近使用排、同 App 窗口紧挨），
  默认选中仍是「上一个用过的窗口」，一按 OK 即回切。

- **profile 切换提示条**：切到对基础态键义有专属改写的 App 时（如飞书 OK=⌘Return），
  屏底提示条闪现 2.5 秒告知当前键义，随后自动收起；无专属改写的 App 不打扰。

### 修复

- **同 App 多窗口切不过去**：目标窗口此前按标题匹配 AX 窗口，标题相同/为空时命中错窗或只前置 App。
  改为按 CGWindowID 定位（`_AXUIElementGetWindow` 动态解析），标题仅在无法取 ID 时兜底；前置前先取消最小化并设主窗口/焦点。
- **原生标签页切不到**：未选中的标签页不在 AX 窗口列表里（Ghostty 实测）。AX 找不到时按标题按下
  AXTabGroup 的标签按钮（同名逐个按并用焦点窗口 ID 核对）；AX 完全不可见（其他 Space）时用 SkyLight
  按窗口 ID 置前兜底（`SkyLightFocus`，dlsym 动态解析）。
- **Mac 内置麦克风模式仍启停 BlackHole 导致爆音**：模式 B 的设计契约是遥控器只负责触发
  语音工具、由 Mac 麦克风收音，但运行时此前仍无条件启动、写入并停止 BlackHole 的
  `AVAudioEngine`。现在模式 B 与关闭模式完全绕过 PCM/BlackHole，仅保留首个真实 BLE
  音频帧触发语音工具的防抖；遥控器麦克风模式保持原行为。
- **per-app 设的 OK 组合键被引擎静默丢弃**：基础态（层 0）的 OK 短按此前被硬编码成
  纯 Return，`fireTap` 根本不读 profile 的 `ok.tap`——GUI 允许你设、`config.json` 也存得下，
  运行时却整条忽略，用户只看到「设了没用」。典型场景：飞书把发送设成 ⌘+Enter，遥控 OK
  发出的纯 Enter 只会换行。现在 **per-app profile 的显式声明放行**（OK 的语义仍是
  「确认/发送」，只是换了发送键），`global` 与继承值仍受保护，一次误设不会污染所有 App。
  方向键与返回键**不在**放行范围：它们在基础态必须保持光标/删除语义，这类 App 专属动作
  的正确归属是控制模式（`layers["2"]`）。
- **飞书里进不了 App 控制模式**：旧「飞书会议」预设把 `tv.tap` 占成静音快捷键，槽级覆盖
  直接盖掉 global 的「TV = 进/出控制模式」，连带控制模式 HUD 与提示条也永远不出现。
  飞书聊天与会议本是同一个 App（`com.electron.lark`），现合并为单个「飞书」预设：
  OK=⌘Return 发送、静音移到控制模式的菜单键、TV 归还给控制模式。
  配置版本升到 **v8** 自动迁移；只回收值仍等于老预设的那一条，用户改过的绑定不动。

## [0.2.0] — 2026-07-20

### 新增

- Home 单按直接进入调度中心，支持左右键跨桌面切换；菜单键窗口选择器改为
  三段流程（全局 App/桌面 → 当前 App → 关闭），默认优先全局范围。
- 支持 App 的默认映射不再覆盖 Home/菜单基础语义；常驻 Dock + 菜单栏双入口，
  关闭设置窗口不退出服务；系统功能菜单精简。
- 各模式（窗口选择/系统菜单/教程/App 轮盘/鼠标模式/锁定控制层）统一空闲自动退出。

### 修复

- **事件注入通道彻底失效后无法自愈**：`CGEventTap` 创建失败或被系统摧毁（非「被禁用」，
  是连 `CFMachPort` 都不在了）时，30 秒健康检查与体检页「重建通道」按钮此前都会直接
  放弃处理——按键映射全部失灵后只能靠手动退出重开 App 才能恢复。现在两条路径都会先
  尝试重建 `CGEventTap` 本身，再重装 `hidutil` 中转映射。
- **体检页「事件注入通道」状态误报**：`model.degraded` 此前被两套独立逻辑同时写入
  （健康监控的综合判定 + tap 独占状态的直接覆盖），互相打架，可能把「hidutil 映射仍缺失」
  的真实故障态错误地清成正常。现在只保留健康监控这一个权威来源。
- **语音键触发的耳机杂音**：默认麦克风切换到 BlackHole 之前没有像豆包触发键一样等第一个
  真实音频帧，遥控器 BLE START/STOP 抖动会导致每次抖动都强行切一次系统默认输入设备，
  是 Bluetooth 耳机反复重新协商音频 profile 从而产生杂音的直接原因。现在麦克风切换与
  豆包触发共用同一套「等首帧」防抖，消除了抖动导致的重复触发。

## [0.1.0] — 2026-07-19

首个公开预览版：把小米蓝牙遥控器 2 Pro 变成 macOS 的全能控制台。

### 新增

- **语音输入**：按住语音键对遥控器说话，文字直接落进当前输入框。全链路走遥控器内置麦克风
  → ATVV 私有 GATT → IMA ADPCM 解码 → BlackHole 虚拟声卡 → 豆包输入法，自动完成。
- **13 键映射引擎**：每个物理键支持单击 / 长按 / 双击 / 层 / 手势（OK+方向）多种触发位，
  一颗遥控器压出数十个动作位；默认配置为「零同按组合」，单手拇指即可完成全部操作。
- **高级动作系统**：合成按键（含左右修饰键）、窗口切换、Ghostty / 浏览器标签跳转、
  自动聚焦输入框（三级兜底）、鼠标模式、宏与 shell 脚本。
- **App 控制模式**：TV 键进入 per-app 高级操作层并弹出 HUD 提示，方向 / OK / 返回 / 音量±
  在模式内执行当前 App 的专属动作。
- **AI 批准层**：终端 App 里 OK＝批准、返回＝拒绝、音量±＝切换 Agent、菜单＝Shift+Tab，
  为 AI Coding Agent 的确认流定制。
- **窗口选择器浮层**：菜单键弹出，左右选窗、上下扩范围（当前 App → 所有 App）。
- **批准提醒子系统**：Unix socket 事件链路 + Claude Code hooks 一键注入，Agent 需要确认时提醒。
- **预设库**：内置 Ghostty / 微信 / 浏览器 / 视频播放器等 profile，overlay 继承模型，
  支持一键导入与 JSON 导出分享。
- **SwiftUI 设置界面**：遥控器示意图 + 录制式绑定 + 语音页，不改 JSON 即可完成全部配置。
- **三步首启向导**：逐项引导蓝牙 / 输入监控 / 辅助功能授权。
- **健康自愈**：`--doctor` 一键体检并修复权限 / BlackHole / 残留映射等常见问题；
  单实例锁、残留 `hidutil` 映射自修复、健康状态机、开机自启。
- **逃生键**：长按菜单键 1.5 秒强制清空所有层、退出 App 控制模式并关闭全部浮层（硬编码兜底）。
- **打包与分发**：`build.sh`（swiftc 直编，只需 Command Line Tools）、固定自签证书、
  `.app` 组装、DMG / zip 打包与 `package-lint.sh` 校验。
- **CI/CD**：GitHub Actions 构建自检；打 `v*` tag 自动发布 Release（DMG + zip，ad-hoc 通道）。

### 已知限制

- App 未做 Apple 公证：首次打开需右键 → 打开，每次升级需重新授权一次（约 30 秒，配置不丢失）。
- 语音输入需另装 BlackHole 2ch 与豆包输入法。
- Secure Input（密码输入）期间方向键可能以中转键泄漏进前台，v1 接受此限制。

[未发布]: https://github.com/godarrenw/mi_remote_control/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/godarrenw/mi_remote_control/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/godarrenw/mi_remote_control/releases/tag/v0.1.0
