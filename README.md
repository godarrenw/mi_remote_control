<div align="center">

# MiRemote

**小米蓝牙遥控器 2 Pro → macOS 全能控制台**
躺着就能指挥 AI 写代码：按住语音键对遥控器说话直接出字，13 个键映射成 Mac 的任何操作。

[![CI](https://github.com/godarrenw/mi_remote_control/actions/workflows/ci.yml/badge.svg)](https://github.com/godarrenw/mi_remote_control/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/godarrenw/mi_remote_control?display_name=tag&sort=semver&color=blue)](https://github.com/godarrenw/mi_remote_control/releases)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)](https://swift.org)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow)](LICENSE)
[![zero dependency](https://img.shields.io/badge/dependencies-0-brightgreen)](Package.swift)

**中文** · [English](README.en.md)

<img src="docs/screenshot-main.png" alt="MiRemote 设置界面" width="720">

</div>

> **MiRemote** turns a Xiaomi Bluetooth Remote 2 Pro into a full macOS controller. Hold the
> voice key and talk — your speech is typed into the focused field via a private ATVV audio
> channel and an IME. The 13 physical keys map to keystrokes, window switching, tab jumping,
> a mouse mode, per-app profiles, and an "approve/reject" layer for AI coding agents. Native
> Swift 6, zero third-party dependencies.

---

## 为什么做这个

一个躺在沙发上就能指挥终端里 AI Agent 的遥控器：说话写代码，方向键翻结果，一个键批准/拒绝
Agent 的改动。小米这颗遥控器便宜、手感好、带麦克风，蓝牙链路上按键和语音是两条独立通道，
刚好能被 Mac 全接管。

## 核心特性

- **语音输入** — 按住语音键对遥控器说话，文字落进当前输入框。走遥控器内置麦克风 →
  ATVV 私有 GATT → IMA ADPCM 解码 → BlackHole 虚拟声卡 → 豆包输入法，全自动。
- **13 键 × 多触发** — 每个键支持 tap / hold / double / 层 / 手势（OK+方向），
  一颗遥控器压出数十个动作位。默认配置**零同按组合**（单手拇指全序列化操作），
  同按手势能力保留给高级用户自配。
- **App 控制模式** — TV 键进入 per-app 高级操作层，弹出 HUD 提示；方向/OK/返回/音量±
  在模式内执行当前 App 的专属动作。
- **AI 批准层** — 终端 App 里 OK=批准、返回=拒绝、音量±=切 Agent、菜单=Shift+Tab，
  给 AI Coding Agent 的确认流量身定制。
- **窗口选择器** — 菜单键弹出浮层，左右选窗、上下扩范围（当前 App → 所有 App），
  OK 确认、返回关闭。
- **健康检查** — `--doctor` 检查权限、遥控器连接、设备映射和 BlackHole。
- **预设库** — 内置 Ghostty / 微信 / 浏览器 / 视频播放器等 profile，overlay 继承模型，
  一键导入、JSON 导出分享。
- **零依赖** — 全部原生框架（CoreBluetooth / IOKit / CoreGraphics / AVFoundation /
  SwiftUI），无任何第三方包。

## 架构一览

```
┌─────────── 遥控器 (BLE) ───────────┐
│  通道1: 按键 = 标准 HID (系统接管)   │
│  通道2: 语音 = ATVV 私有 GATT 服务   │
└───────────────┬───────────────────┘
                │
┌───────────────▼─── MiRemote ──────────────────────────┐
│ HIDEngine        CoreBluetooth/ATVV                    │
│ (被动 IOHID)     (握手→ADPCM解码→PCM)                  │
│      │                 │                               │
│      │                 │                               │
│ MappingEngine     AudioBridge                          │
│ (层/长按/双击/     (PCM→BlackHole 虚拟声卡)             │
│  手势/per-app)         │                               │
│      │                 ▼                               │
│ ActionSystem      豆包输入法选 BlackHole 当麦克风 → 文字 │
│ (按键/窗口/标签/                                        │
│  聚焦/鼠标/宏/脚本)                                     │
└────────────────────────────────────────────────────────┘
```

按键走被动 IOHID 监听，读取遥控器的原始 usage。设备限定的 HID 映射把标准按键映射到 F21，
用于抑制系统默认动作。基础方向键按下即移动，长按时由 App 有界连发。语音仍走独立的 ATVV 私有 GATT，
由 CoreBluetooth 直连。

## 快速开始

```bash
# 1. 构建（只需 Command Line Tools，不用完整 Xcode）
./build.sh
.build/miremote --self-test      # 内置自检应全绿

# 2. 打包（首次需先建固定签名证书，见下）
./scripts/setup-signing.sh       # 一次性：创建 "MiRemote Dev" 自签证书
./scripts/package.sh             # 组装 + 签名 .app → dist/
./scripts/make-dmg.sh            # 打成 DMG → dist/MiRemote-<version>.dmg

# 3. 首次授权：向导会逐项引导蓝牙 / 输入监控 / 辅助功能
```

> 用 `./build.sh`（swiftc 直编）而非 `swift build`：CLT 不带 XCTest，测试编进二进制用
> `--self-test` 跑。想只看 GUI 用 `.build/miremote --ui-preview`。

## 键位速查

| 键 | 单击 | 长按 |
|---|---|---|
| 方向 ↑↓←→ | 光标移动 | 连续移动 |
| OK | 回车 | —（可自定义；部分 App 预设内=Ctrl+C 等） |
| 返回 | 删除 / 关闭浮层 | — |
| 主页 | 调度中心（进入后左右切桌面；再按 Home/菜单退出） | 当前 App 映射教程浮层 |
| 菜单 | 窗口选择器浮层 | 完整系统功能菜单浮层 |
| TV | 进/出 App 控制模式 | App 轮盘（弹出后可松手，方向选 App，OK/再按 TV 确认，返回取消，3s 自关） |
| 音量 ± | 音量（控制模式内=上一个/下一个） | 连续调 |
| 语音 | 按住说话 → 出字 | — |
| 电源 | 显示器睡眠 | 鼠标模式开关（方向键移指针、OK=点击） |

**用音量键滚动**　在「按键映射」里，把音量 ＋／− 的短按分别设为「鼠标滚轮 → 向上／向下」。
按住连续滚动需要该键没有其他长按动作。场景映射的长按留空时会继承全局长按，必要时也请清除全局长按。
滚轮作用于鼠标指针所在区域。想边打字或听写边翻对话，
把指针移到对话记录上即可滚动，输入框可以继续保持焦点。

**迷路了？长按菜单键 1.5 秒 = 逃生键**：无论当前在哪个层、开着什么浮层，都会强制清空
所有层、退出 App 控制模式并关闭全部浮层，回到基础状态（硬编码兜底，不受配置影响）。

层激活 / 鼠标模式 / 语音中三种隐藏态都会在菜单栏图标变色 + 屏幕角标上同步显示。
双击判定窗口默认 250ms，只对配置了双击动作的键生效（如 Zoom 预设的 TV 键），
其余键短按零延迟。完整触发模型与默认配置见 [DESIGN.md §3](DESIGN.md)。

## 截图

![MiRemote 设置界面](docs/screenshot-main.png)

截图中的「手势」指按住 OK 再按方向键。默认四个方向都没有绑定动作。
打开「按键映射」，选中 OK，在「手势（按住 OK + 方向键）」给任一方向选动作即可。

<!--
  演示 GIF 与更多截图待补：
  - docs/demo-voice.gif     语音打字全流程（按住说话 → 出字）
  - docs/shot-hud.png       App 控制模式 HUD / 窗口选择器浮层
  - docs/shot-voice.png     语音页（电平表 + BlackHole 状态）
-->
_（语音打字演示 GIF 待补）_

## FAQ

**升级后按键没反应？** 正常现象，不是坏了：MiRemote 没做 Apple 公证，**每次升级新版本，
macOS 都会要求重新授权一次**（系统设置 → 隐私与安全性 → 输入监控 / 辅助功能，把 MiRemote
删掉重新勾选）。整个过程约 30 秒，**你的按键设置不会丢失**（配置文件不受升级影响）。
自己从源码开发的例外：本机用固定 `MiRemote Dev` 证书 + 固定 bundle id 重编译不掉权限，
用临时（ad-hoc）签名则每次都掉，所以 `package.sh` 在缺证书时会硬失败而非回退。

**豆包只显示「自动检测」？** 在 MiRemote 的「语音 → 输入模式」选「Mac 内置麦克风」，用遥控器触发听写。在豆包中选 Mac 麦克风。若豆包跟随系统默认输入，就在 macOS「系统设置 → 声音 → 输入」选择 Mac 麦克风。

要用遥控器收音，请先把输入模式切回「遥控器麦克风」。如果已安装豆包可识别的 MiRemoteV 2ch，在「语音 → 豆包输入法与虚拟声卡」里选中它，退出并重新打开 MiRemote，再到豆包选择同一设备。

**为什么语音要 BlackHole？** 遥控器麦克风的音频先解码成 PCM，需要一个虚拟声卡把它喂给
输入法当麦克风。安装 [BlackHole 2ch](https://existential.audio/blackhole/)（免费）后在
豆包输入法里把麦克风选成 BlackHole 2ch 即可。它不设为系统默认设备，不影响正常通话。

**退出后遥控器按键异常？** 正常退出时 MiRemote 会尝试恢复设备映射。
如果退出后仍有 F21 映射残留，断开并重新连接蓝牙遥控器即可重建 HID 服务。
macOS 会整表替换按键映射。请在 MiRemote 退出后再用其他工具修改同一遥控器的映射。

## 自定义

MiRemote 默认按作者的环境开箱即用（小米蓝牙遥控器 2 Pro + BlackHole 2ch + 豆包输入法 +
Ghostty 等常用 App），但这些都不是硬性要求：**缺哪样，对应功能自动降级，其余照常**；
想换哪样，改 `~/Library/Application Support/MiRemote/config.json` 即可（改 `settings`
里的设备类字段后重启 MiRemote 生效）。

### config.json `settings` 字段参考

| 字段 | 默认（缺省时） | 说明 |
|------|----------------|------|
| `holdMs` | `350` | 长按判定毫秒 |
| `doubleMs` | `250` | 双击判定窗口毫秒 |
| `deleteAllOnHold` | `false` | 文字输入态长按返回=全选删除 |
| `remoteVendorID` | `10007`（0x2717 小米） | 遥控器 USB Vendor ID |
| `remoteProductID` | `12984`（0x32B8） | 遥控器 USB Product ID |
| `voiceOutputDevice` | `"BlackHole 2ch"` | 语音输出虚拟声卡名（前缀匹配），同时是语音会话期间默认麦克风的切换目标 |
| `terminalApps` | `[]` | 追加的终端类 bundle id（`focus_input` 一键聚焦白名单，与内置 Terminal/iTerm2/Ghostty/kitty/WezTerm/Warp/Alacritty/Hyper 合并） |

语音触发三件套不在 `settings`，在 `voiceProfiles`（可按 App 覆盖）：
`keyName`（触发键，如 `right_option`/`fn`/`f13`）、`mode`（`hold` 按住说话 /
`tap` 单击开关 / `double` 双击开始、单击结束）、`imeBundlePrefix`（要切换到的输入法 bundle 前缀，
`null` = 独立语音 App 不切输入法）。`tap` 只在按下时发一次单击，松开不再补发，
这样「单击开始 / 再击结束」才是第二次按下才关；`double` 则在按下时发双击开始、松开时发单击结束。
须与语音工具的触发方式一致。优先级：**CLI 标志 > config.json > 内置默认**。

单击开关模式在第一次按下时开始录音，回到发起录音的 App 后再按结束。会话期间切到
其他 App，语音键会等待你切回。遥控器麦克风模式下，若 MiRemote 切换了系统默认输入，
松手后会保留虚拟声卡。遥控器若停止传音，这段时间录到的是静音。

正常结束时约 1.2 秒后还原默认输入，手动改选的输入会保留。关闭 MiRemote、断连、
切换输入模式或从第一次按下起满 60 秒时，MiRemote 会清理会话并回收自己切换的输入。
目标工具是否仍在录音，以工具内的状态为准，可在工具内手动停止。

### 换别的遥控器型号

1. 在 `settings` 里改 `remoteVendorID` / `remoteProductID`（十进制；系统信息 → 蓝牙/USB
   可查，或 `hidutil list` 找你的设备）。`hidutil` 匹配串会随之同步生成，无需另改。
2. 按键 usage 若与小米不同：GUI「映射」页有按键学习模式（按一下识别）；usage 对照表在
   `Sources/MiRemote/App/Contracts.swift` 的 `RemoteKey.usageMap`，PR 欢迎。
3. 遥控器没连也没关系：所有服务正常待机，连上即用。

### 换别的语音识别工具（superwhisper / Typeless / 系统听写…）

改 `voiceProfiles.global` 三件套即可，例如：

```jsonc
// superwhisper（独立 App，按住 fn 说话）
"voiceProfiles": { "global": { "keyName": "fn", "mode": "hold", "imeBundlePrefix": null } }
// Typeless（默认 right_option 按住）
"voiceProfiles": { "global": { "keyName": "right_option", "mode": "hold", "imeBundlePrefix": null } }
```

没装豆包/目标输入法时：触发键照常发送，只是跳过输入法切换（日志会提示）。
没装 BlackHole 时：语音出字进「未配置」态，按键映射全功能不受影响，`--doctor` 一句话指路。

### 换终端 / 浏览器 / 常用 App

预设只是往 `profiles` 写入以 bundle id 命名的覆盖层：在 GUI 预设库里挑一个最接近的应用后，
把 `config.json` 里对应 profile 键名复制一份、改成你的 App 的 bundle id（
`osascript -e 'id of app "YourApp"'` 可查）即可。终端类 App 记得同时加进 `terminalApps`。
预设引用的 App 没安装也无妨：应用预设正常，运行时 `open_app` 找不到才记一条日志。

## 安装（分发包）

拿到 `.dmg` 或 `.zip` 的朋友：

1. 打开 DMG，把 `MiRemote.app` 拖进「应用程序」；或解压 zip 后拖入。
2. **首次打开**：右键（或按住 Control 点击）MiRemote.app → 打开 → 再点「打开」。
   直接双击会提示"无法验证开发者"（没做 Apple 公证），属正常，右键打开即可；
   若仍被拦，去「系统设置 → 隐私与安全性」页面底部点「仍要打开」。
3. 按向导授予蓝牙 / 输入监控 / 辅助功能三项权限，改完权限没生效就退出重开一次
   （注意：点窗口红叉只是关窗不是退出，请从菜单栏图标选「退出」再重开）。
4. **每次升级新版本，macOS 会要求重新授权一次**（约 30 秒，设置不会丢失）——
   这是未公证 App 的正常安全机制，见 FAQ「升级后按键没反应？」。
5. 遥控器连不上：长按 **主页+返回 3 秒**，在系统蓝牙里找到遥控器并点连接。
   部分型号的指示灯不会闪烁。配对前请退出官方「小米遥控器助手」，使用 MiRemote 时也请保持退出，避免争用设备。

语音打字额外需要装 BlackHole 2ch 与豆包输入法，见上方 FAQ。

<!-- Homebrew tap（计划 v2 提供）：
brew install --cask godarrenw/tap/miremote
届时 cask 会自动处理下载与首次打开，仍需手动授予三项系统权限。 -->

## Roadmap

当前是 v0.1.0 公开预览版，核心语音链路与按键引擎已在真机跑通。接下来的方向：

- **Homebrew cask 分发** — 提供 `brew install --cask` 一键安装，免去右键打开。
- **Apple 公证** — 拿到开发者账号后对分发包做公证，消除「每次升级重新授权」的摩擦。
- **按键自学习** — UI 里「按一下识别按键」，让 usage 表按实测 report 动态适配不同固件。
- **更多内置预设** — 扩充视频 / 会议 / 阅读等场景 profile，社区可 PR 贡献。
- **鲁棒性打磨** — 收窄 Secure Input 期间方向键泄漏等已知限制，完善故障注入覆盖。

完整里程碑与设计取舍见 [DESIGN.md §9](DESIGN.md) 与 [TESTPLAN.md](TESTPLAN.md)。

## 致谢

- [open-voice-bridge](https://github.com/) — ATVV 协议与 IMA ADPCM 解码的开源参考实现。
- [BlackHole](https://existential.audio/blackhole/) — 免费开源虚拟声卡（GPLv3）。

## License

[MIT](LICENSE) © MiRemote contributors
