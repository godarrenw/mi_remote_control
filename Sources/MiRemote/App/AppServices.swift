import Foundation
import AppKit

// M5：把原 main.swift 的接线逻辑抽成可复用的服务容器，
// CLI 模式与 GUI 模式共用同一套接线，不复制两份。

func ts() -> String {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    return f.string(from: Date())
}

func log(_ msg: String) {
    FileHandle.standardError.write("[\(ts())] \(msg)\n".data(using: .utf8)!)
}

// MARK: - 配置读写（ConfigStore：UI 与 CLI 共用，路径可注入便于自测）

enum ConfigStore {
    /// 默认配置文件 URL（~/Library/Application Support/MiRemote/config.json）
    static func defaultURL() -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MiRemote")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("config.json")
    }

    /// 读配置；解析失败返回 nil（调用方决定回退策略，原文件保留未动）。
    static func load(from url: URL) -> MappingConfig? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(MappingConfig.self, from: data)
    }

    /// 只读加载（文件不存在或解析失败返回 nil，绝不创建文件）。
    /// 启动早期读 settings（遥控器 VID/PID、声卡名等）用——语音-only 模式不应因此落盘配置。
    static func loadIfExists(at path: String?) -> MappingConfig? {
        load(from: path.map { URL(fileURLWithPath: $0) } ?? defaultURL())
    }

    /// 写配置（pretty + sortedKeys，便于用户手改与 diff）。
    @discardableResult
    static func save(_ config: MappingConfig, to url: URL) -> Bool {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(config) else { return false }
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            log("配置写入失败: \(error)")
            return false
        }
    }
}

func loadOrCreateConfig(at path: String? = nil) -> MappingConfig {
    let url = path.map { URL(fileURLWithPath: $0) } ?? ConfigStore.defaultURL()
    if FileManager.default.fileExists(atPath: url.path) {
        if let loaded = ConfigStore.load(from: url) {
            let cfg = migrateConfigIfNeeded(loaded)
            if cfg.version != loaded.version, ConfigStore.save(cfg, to: url) {
                log("配置已升级到 v\(cfg.version)，已补齐内置 Profile（用户已有绑定保持不变）")
            }
            log("配置已加载: \(url.path)")
            return cfg
        }
        // Action 严格解码：未知 type/缺字段会走到这里。明确告知回退，绝不静默。
        log("配置解析失败，使用默认配置（原文件保留未动）: \(url.path)")
        return defaultConfig()   // 不覆盖用户的问题文件，便于修复
    }
    let cfg = defaultConfig()
    if ConfigStore.save(cfg, to: url) {
        log("已生成默认配置: \(url.path)")
    }
    return cfg
}

/// 分阶段迁移；每一阶段只执行一次，用户日后主动删除的 Profile 不会被补回。
func migrateConfigIfNeeded(_ input: MappingConfig) -> MappingConfig {
    guard input.version < MappingConfig.currentVersion else { return input }
    var cfg = input
    if cfg.version < 2 {
        if cfg.profiles["global"] == nil { cfg.profiles["global"] = [:] }
        for preset in Presets.all { Presets.apply(preset, to: &cfg) }
        // 导航交互的明确入口：菜单键点按开关导航模式。
        var menu = cfg.profiles["global"]?["menu"] ?? KeyBinding()
        menu.tap = .layerToggle(3)
        cfg.profiles["global"]?["menu"] = menu
        if cfg.settings.doubleMs < 150 { cfg.settings.doubleMs = 250 }
        cfg.version = 2
    }
    if cfg.version < 3 {
        var rules = cfg.voiceProfiles ?? [:]
        if rules["global"] == nil { rules["global"] = VoiceTriggerRule() }
        cfg.voiceProfiles = rules
        cfg.version = 3
    }
    if cfg.version < 4 {
        migrateToMentalModelV2(&cfg)
        cfg.version = 4
    }
    if cfg.version < 5 {
        // Home 双击不能连续执行两次“显示桌面”（结果是一来一回）；
        // 为双击设置独立语义后，MappingEngine 会在双击窗口内决断单/双击。
        var g = cfg.profiles["global"] ?? [:]
        var home = g["home"] ?? KeyBinding()
        home.double = .system("mission_control")
        g["home"] = home
        cfg.profiles["global"] = g
        cfg.version = 5
    }
    if cfg.version < 6 {
        // 支持 App 的预设曾把 Home/菜单基础槽改成聚焦、地址栏、字幕等语义，
        // 造成同一实体键随 App 变义。将有用的 App 专属动作搬到 TV 控制模式（层2），
        // 基础态回归 global；只处理内置支持 App，不动用户自建 Profile。
        let supported = Set(Presets.all.compactMap(\.bundleID))
        for profileName in supported {
            guard var profile = cfg.profiles[profileName] else { continue }
            for key in ["home", "menu"] {
                guard var binding = profile[key] else { continue }
                var layers = binding.layers ?? [:]
                if layers["2"] == nil {
                    if key == "home", let tap = binding.tap {
                        layers["2"] = tap
                    } else if key == "menu" {
                        // 旧媒体/演示预设的真正功能放在 hold；tap=导航层开关丢弃。
                        if let hold = binding.hold {
                            layers["2"] = hold
                        } else if let tap = binding.tap, tap != .layerToggle(3) {
                            layers["2"] = tap
                        }
                    }
                }
                binding.tap = nil
                binding.hold = nil
                binding.double = nil
                binding.layers = layers.isEmpty ? nil : layers
                profile[key] = binding
            }
            cfg.profiles[profileName] = profile
        }
        cfg.version = 6
    }
    if cfg.version < 7 {
        // Home 单按直接进入调度中心；移除双击，保证松开即触发、没有双击等待。
        var g = cfg.profiles["global"] ?? [:]
        var home = g["home"] ?? KeyBinding()
        home.tap = .system("mission_control")
        home.double = nil
        g["home"] = home
        cfg.profiles["global"] = g
        cfg.version = 7
    }
    if cfg.version < 8 {
        // v8：飞书聊天与会议是同一个 App，旧「飞书会议」预设把 tv.tap 占成静音，
        // 槽级覆盖直接盖掉 global 的「TV=进/出 App 控制模式」——结果是飞书里
        // 按 TV 只发静音、进不了控制模式，连带控制模式 HUD/提示条也永远不出现。
        // 这里把 TV 归还给控制模式，静音搬进控制模式的菜单键。
        // 只回收「值仍等于老预设」的那一条，用户改成别的一律不动。
        let bundle = "com.electron.lark"
        let legacyMute = Action.keyStroke(key: "d", mods: ["left_option", "left_shift"])
        if var profile = cfg.profiles[bundle], profile["tv"]?.tap == legacyMute {
            var tv = profile["tv"] ?? KeyBinding()
            tv.tap = nil
            profile["tv"] = tv
            var menu = profile["menu"] ?? KeyBinding()
            var layers = menu.layers ?? [:]
            if layers["2"] == nil { layers["2"] = legacyMute }   // 用户已占用则不动
            menu.layers = layers
            profile["menu"] = menu
            cfg.profiles[bundle] = profile
        }
        // 合并后的飞书预设按 slot 级补齐（force=false，不覆盖用户已设的槽位）。
        Presets.apply(Presets.feishu, to: &cfg)
        cfg.version = 8
    }
    if cfg.version < 9 {
        // v9：电源键升级为 JEV / Inbox Hub 入口（短按下一待办，双击/长按语音指令）；
        // 鼠标模式开关迁至控制模式（层2）电源键；补齐 Orca 预设（不改写用户自建 Profile）。
        var g = cfg.profiles["global"] ?? [:]
        var power = g["power"] ?? KeyBinding()
        if power.tap == nil || power.tap == .system("display_sleep") {
            power.tap = .jevNextPending
        }
        if power.hold == nil || power.hold == .mouseMode {
            power.hold = .jevVoiceCommand
        }
        if power.double == nil {
            power.double = .jevVoiceCommand
        }
        var layers = power.layers ?? [:]
        if layers["2"] == nil || layers["2"] == .focusInput {
            layers["2"] = .mouseMode
        }
        power.layers = layers
        g["power"] = power
        cfg.profiles["global"] = g
        Presets.apply(Presets.orca, to: &cfg)
        cfg.version = 9
    }
    if cfg.version < 10 {
        // v10：Orca 内音量上下键默认改为 PageUp / PageDown 翻页（不覆盖用户已有自定义）。
        Presets.apply(Presets.orca, to: &cfg)
        cfg.version = 10
    }
    return cfg
}

/// v4：按键心智模型 v2（DESIGN §3.1b）。系统导航键（Home/菜单/TV）的 base 槽位
/// 是心智模型的骨架，强制改写到 v2 语义；用户其余自定义（层内/手势/per-app）保留。
func migrateToMentalModelV2(_ cfg: inout MappingConfig) {
    var g = cfg.profiles["global"] ?? [:]

    var home = g["home"] ?? KeyBinding()
    home.tap = .system("mission_control")       // 单按立即进入调度中心
    home.hold = .overlay("tutorial")            // 当前 App 映射教程浮层
    home.double = nil
    g["home"] = home

    var menu = g["menu"] ?? KeyBinding()
    menu.tap = .overlay("window_picker")        // 窗口选择器浮层
    menu.hold = .overlay("system_menu")         // 完整系统功能菜单浮层
    menu.double = nil
    g["menu"] = menu

    var tv = g["tv"] ?? KeyBinding()
    tv.tap = .layerToggle(2)                    // 进/出 App 控制模式（层2 + HUD）
    tv.hold = .overlay("app_wheel")             // App 轮盘（停留式，DESIGN §3.1b）
    tv.double = nil                             // v2 双击不定义（TV 双击切层已被控制模式取代）
    // 层2 内 TV 不再直选数字：留空让 tap 回退 layerToggle(2)，保证「再按 TV 退出模式」。
    tv.layers?.removeValue(forKey: "2")
    g["tv"] = tv

    // 零同按原则（DESIGN §3.1b）：默认不再注入 OK hold=瞬时层；用户已设的 hold 保留。

    // 层2 音量± 由旧「数字 2/3 直选」改为「切 Agent（上一个/下一个标签）」。
    var volUp = g["volUp"] ?? KeyBinding()
    if volUp.tap == nil { volUp.tap = .system("volume_up") }
    if volUp.layers?["2"] == .keyStroke(key: "2", mods: []) {
        volUp.layers?["2"] = .tabJump(dir: 1, index: nil)
    }
    g["volUp"] = volUp
    var volDown = g["volDown"] ?? KeyBinding()
    if volDown.tap == nil { volDown.tap = .system("volume_down") }
    if volDown.layers?["2"] == .keyStroke(key: "3", mods: []) {
        volDown.layers?["2"] = .tabJump(dir: -1, index: nil)
    }
    g["volDown"] = volDown

    cfg.profiles["global"] = g

    // per-app 清理：旧预设的「TV 双击=layer_toggle(2)」与旧 TV tap 接线让位给控制模式。
    let staleTvTaps: [Action] = [
        .keyStroke(key: "return", mods: ["left_cmd", "left_shift"]),   // 旧 Ghostty 预设
        .keyStroke(key: "1", mods: []),                                 // 旧 Codex/Claude 桌面预设
    ]
    for (name, profile) in cfg.profiles where name != "global" {
        guard var tvB = profile["tv"] else { continue }
        if tvB.double == .layerToggle(2) { tvB.double = nil }
        if let tap = tvB.tap, staleTvTaps.contains(tap) { tvB.tap = nil }
        var p = profile
        p["tv"] = tvB
        cfg.profiles[name] = p
    }
}

func defaultConfig() -> MappingConfig {
    // 默认配置 = 按键心智模型 v2（DESIGN §3.1b，2026-07-19 定稿）：
    //   内容操作：方向/OK/返回原生直通（引擎保护）。
    //   同级切换：音量± = 系统音量（跟键帽一致）；控制模式内 = 切 Agent/标签。
    //   系统导航：Home 单击=调度中心（左右切桌面）、长按=映射教程浮层；
    //             菜单单击=窗口选择器浮层、长按=系统功能菜单浮层。
    //   App 专用：TV 单击=进/出 App 控制模式（层2+HUD）、长按=App 轮盘浮层（停留式）。
    //   零同按组合：单手拇指操作，「按住 A 再按 B」（OK+方向手势、OK 长按瞬时层）
    //   不进默认配置；引擎能力保留，供高级用户自配。层1 数据保留但默认无入口。
    var cfg = MappingConfig()
    cfg.voiceProfiles = ["global": VoiceTriggerRule()]
    cfg.profiles["global"] = [
        "up":      KeyBinding(tap: .keyStroke(key: "up_arrow", mods: []),
                              layers: ["1": .system("volume_up")]),
        "down":    KeyBinding(tap: .keyStroke(key: "down_arrow", mods: []),
                              layers: ["1": .system("volume_down")]),
        "left":    KeyBinding(tap: .keyStroke(key: "left_arrow", mods: [])),
        "right":   KeyBinding(tap: .keyStroke(key: "right_arrow", mods: [])),
        "ok":      KeyBinding(tap: .keyStroke(key: "return", mods: [])),
        "back":    KeyBinding(tap: .keyStroke(key: "delete", mods: []),
                              layers: ["1": .system("previous_app")]),
        "menu":    KeyBinding(tap: .overlay("window_picker"),
                              hold: .overlay("system_menu"),
                              layers: ["1": .system("next_app")]),
        "home":    KeyBinding(tap: .system("mission_control"),
                              hold: .overlay("tutorial"),
                              double: nil,
                              layers: ["1": .system("mission_control")]),
        // TV 单击 = 进/出 App 控制模式（层2；HUD 由 GUI 随层变化显示）；
        // 长按 = App 轮盘浮层（停留式：弹出后可松手，方向选、OK/再按 TV 确认、
        // 返回取消、3s 超时自关；浮层打开期间按键走 uiCapture 路由，UI 侧实现）。
        "tv":      KeyBinding(tap: .layerToggle(2),
                              hold: .overlay("app_wheel"),
                              layers: ["1": .system("app_expose")]),
        // 电源键 = JEV / Inbox Hub（短按=下一待处理会话，双击/长按=语音指令/消歧）；
        // 鼠标模式开关迁至控制模式（层2）电源键，保留开箱可达入口。
        "power":   KeyBinding(tap: .jevNextPending,
                              hold: .jevVoiceCommand,
                              double: .jevVoiceCommand,
                              layers: ["2": .mouseMode]),
        "volUp":   KeyBinding(tap: .system("volume_up")),
        "volDown": KeyBinding(tap: .system("volume_down")),
        "voice":   KeyBinding(tap: .voice),
    ]
    // 内置预设并入默认配置：App 控制模式绑定(层2)/多agent跳转 进 global，媒体/会议进 per-app overlay。
    // 不覆盖上面已设的槽位（apply 默认 force=false）。
    for p in Presets.all { Presets.apply(p, to: &cfg) }
    return cfg
}

// MARK: - 电平计（GUI 语音页实时电平表的数据源）

final class LevelMeterSink: PCMSink, @unchecked Sendable {
    /// 每批样本的 RMS（0…1），在 ATVV 队列上回调，消费方自行切主线程。
    var onLevel: ((Float) -> Void)?

    func streamStarted(sampleRate: Double) { onLevel?(0) }
    func write(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        var acc = 0.0
        for s in samples { let d = Double(s); acc += d * d }
        let rms = (acc / Double(samples.count)).squareRoot() / 32768.0
        onLevel?(Float(min(1, rms)))
    }
    func streamStopped() { onLevel?(0) }
}

// MARK: - 语音链路（M1）

final class VoiceBridgeApp: ATVVBridgeDelegate {
    private let decoder = ADPCMDecoder()
    private let post: PCMPostprocessor
    private let sink: PCMSink
    private let verbose: Bool

    static let stopTailTimeout: DispatchTimeInterval = .seconds(3)
    static let micRestoreRetryDelay: DispatchTimeInterval = .milliseconds(300)
    static let micRestoreMaxRetries = 3
    static let shutdownMicRestoreMaxRetries = 3
    static let shutdownMicRestoreRetryDelayUs: useconds_t = 50_000

    /// 跨队列生效的单击请求阀门：discardTap 立即作废，VoiceTrigger 队列发键前直接读锁复核。
    private final class TapRequestGate: @unchecked Sendable {
        private let lock = NSLock()
        private var activeToken: UInt64?

        func activate(_ token: UInt64) {
            lock.withLock { activeToken = token }
        }

        func isActive(_ token: UInt64) -> Bool {
            lock.withLock { activeToken == token }
        }

        func clear(_ token: UInt64) {
            lock.withLock {
                if activeToken == token { activeToken = nil }
            }
        }

        func invalidate() {
            lock.withLock { activeToken = nil }
        }
    }

    /// ATVV 回调、设置更新和定时恢复共用同一队列，旧计时器不能踩到新会话。
    let queue = DispatchQueue(label: "com.miremote.atvv", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Void>()
    private var routeRemoteAudio = true
    private var switchInput: Bool
    private var triggerEnabled: Bool

    func configureVoiceMode(routeRemoteAudio: Bool, switchInput: Bool, doubao: Bool) {
        queue.sync {
            let micRoutingChanged = (self.routeRemoteAudio && self.switchInput) != (routeRemoteAudio && switchInput)
            let lostTrigger = triggerEnabled && !doubao
            self.routeRemoteAudio = routeRemoteAudio
            self.switchInput = switchInput
            triggerEnabled = doubao
            if lostTrigger { pendingTrigger = false }
            if micRoutingChanged || lostTrigger {
                let hadTap = discardTap()
                if sessionRoutedRemoteAudio {
                    sink.streamAborted()
                    sessionRoutedRemoteAudio = false
                }
                if hadTap && sessionActive {
                    stopTimeout?.cancel()
                    stopTimeout = nil
                    sessionActive = false
                    triggered = false
                    onVoiceActive?(false)
                }
                restoreMicrophone(allowRetry: true)
                pendingMicSwitch = false
            }
        }
    }

    private var sessionActive = false
    private var sessionRoutedRemoteAudio = false
    private var sessionID: UInt64 = 0
    private var pendingMicSwitch = false
    private var pendingTrigger = false
    private var triggered = false
    private var micEngaged = false
    private var restoreWork: DispatchWorkItem?
    private var tapTimeout: DispatchWorkItem?
    private var stopTimeout: DispatchWorkItem?
    private var tapSession = TapVoiceSession()
    private let tapRequestGate = TapRequestGate()

    /// GUI 状态反馈钩子（ATVV 队列回调）。
    var onConnection: ((Bool, String?) -> Void)?
    var onVoiceActive: ((Bool) -> Void)?
    var resolveTriggerContext: () -> VoiceTriggerContext = {
        VoiceTriggerContext(processID: nil, config: VoiceTriggerConfig())
    }

    struct VoiceIO {
        var engageMic: (String) -> Bool = DefaultInput.engage
        var restoreMic: () -> Bool = DefaultInput.restore
        var begin: (VoiceTriggerRequest, @escaping (VoiceTriggerBeginResult) -> Void) -> Void = VoiceTrigger.begin
        var end: (Bool) -> Void = VoiceTrigger.end
        var cancel: () -> Void = VoiceTrigger.cancel
        var shutdown: () -> Void = VoiceTrigger.shutdown
    }

    private let io: VoiceIO
    private let schedule: (DispatchTimeInterval, DispatchWorkItem) -> Void
    private let nowNs: () -> UInt64
    private let shutdownSleep: (useconds_t) -> Void

    /// 语音会话期间默认麦克风的切换目标（前缀匹配；默认 BlackHole，配置可换）。
    private let micDeviceName: String

    init(outputName: String?, wavPath: String?, gainDB: Double, verbose: Bool,
         switchInput: Bool, doubao: Bool, micDeviceName: String = "BlackHole",
         extraSink: PCMSink? = nil, sinkOverride: PCMSink? = nil, io: VoiceIO = VoiceIO(),
         schedule: ((DispatchTimeInterval, DispatchWorkItem) -> Void)? = nil,
         nowNs: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
         shutdownSleep: @escaping (useconds_t) -> Void = { usleep($0) }) {
        self.post = PCMPostprocessor(gainDB: gainDB)
        self.verbose = verbose
        self.switchInput = switchInput
        self.triggerEnabled = doubao
        self.io = io
        self.schedule = schedule ?? { [queue] delay, work in
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
        self.nowNs = nowNs
        self.shutdownSleep = shutdownSleep
        self.micDeviceName = micDeviceName
        queue.setSpecific(key: queueKey, value: ())
        if let sinkOverride {
            self.sink = sinkOverride
            return
        }
        var sinks: [PCMSink] = [AudioBridge(deviceName: outputName), SessionWAVArchiveSink()]
        if let wavPath {
            sinks.append(WAVSink(url: URL(fileURLWithPath: wavPath)))
        }
        if let extraSink { sinks.append(extraSink) }
        self.sink = sinks.count == 1 ? sinks[0] : TeeSink(sinks)
    }

    func atvvLog(_ message: String) {
        if verbose { log(message) }
    }

    func atvvConnected(deviceName: String) {
        log("已连接: \(deviceName)")
        print("READY")
        onConnection?(true, deviceName)
    }

    func atvvDisconnected(error: String?) {
        log("断开连接\(error.map { ": \($0)" } ?? "")（自动重连中）")
        // 断连也可能发生在两次 tap 之间，此时 ATVV 已经收到 STOP。
        endVoiceSession(aborted: true)
        _ = discardTap()
        restoreMicrophone(allowRetry: true)
        onConnection?(false, nil)
    }

    func atvvVoiceStarted() {
        guard !sessionActive else { return }
        stopTimeout?.cancel()
        stopTimeout = nil
        sessionID &+= 1
        sessionActive = true
        sessionRoutedRemoteAudio = routeRemoteAudio
        // 零帧 START/STOP 抖动不发键、不改系统输入，也不取消已排队的恢复。
        pendingMicSwitch = routeRemoteAudio && switchInput
        pendingTrigger = triggerEnabled
        triggered = false

        log("语音开始")
        onVoiceActive?(true)
        if sessionRoutedRemoteAudio {
            decoder.reset(predictor: 0, stepIndex: 0)
            post.reset()
            sink.streamStarted(sampleRate: 16000)
        }
    }

    func atvvVoiceStopped() {
        endVoiceSession(aborted: false)
    }

    private func endVoiceSession(aborted: Bool) {
        guard sessionActive else { return }
        stopTimeout?.cancel()
        stopTimeout = nil
        log("语音结束")
        onVoiceActive?(false)
        sessionActive = false
        pendingMicSwitch = false
        pendingTrigger = false
        if triggered { io.end(tapSession.isOpen) }
        triggered = false
        if !aborted && !tapSession.isOpen { scheduleMicrophoneRestore() }
        if sessionRoutedRemoteAudio {
            if aborted {
                sink.streamAborted()
            } else {
                sink.streamStopped()
            }
        }
        sessionRoutedRemoteAudio = false
    }

    private func scheduleMicrophoneRestore() {
        guard micEngaged && restoreWork == nil else { return }
        // 给语音工具 1.2 秒收尾，期间默认输入保持在虚拟声卡。
        let work = DispatchWorkItem { [weak self] in
            self?.restoreMicrophone(allowRetry: true)
        }
        restoreWork = work
        schedule(.milliseconds(1_200), work)
    }

    private func restoreMicrophone(allowRetry: Bool = false,
                                   remainingRetries: Int = VoiceBridgeApp.micRestoreMaxRetries) {
        restoreWork?.cancel()
        restoreWork = nil
        guard micEngaged else { return }
        if io.restoreMic() {
            micEngaged = false
            return
        }
        guard allowRetry, remainingRetries > 0 else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.restoreMicrophone(allowRetry: true, remainingRetries: remainingRetries - 1)
        }
        restoreWork = work
        schedule(Self.micRestoreRetryDelay, work)
    }

    @discardableResult
    private func discardTap() -> Bool {
        tapTimeout?.cancel()
        tapTimeout = nil
        tapRequestGate.invalidate()
        let wasOpen = tapSession.reset()
        if wasOpen { io.cancel() }
        return wasOpen
    }

    private func restoreMicrophoneSynchronously(maxRetries: Int) -> Bool {
        restoreWork?.cancel()
        restoreWork = nil
        guard micEngaged else { return true }
        for attempt in 0...maxRetries {
            if attempt > 0 { shutdownSleep(Self.shutdownMicRestoreRetryDelayUs) }
            // 每次重试均通过 DefaultInput.restore 重新读取当前默认输入，若用户已改选则不覆盖并返回 true。
            if io.restoreMic() {
                micEngaged = false
                return true
            }
        }
        log("退出时恢复默认输入失败（已重试 \(maxRetries) 次），请检查系统默认麦克风是否仍停留在 \(micDeviceName)")
        return false
    }

    /// 先排空 ATVV 回调，再在生命周期线程同步清理触发键。返回默认输入是否已安全归还（或确认用户改选）。
    @discardableResult
    func forceEndSessionIfActive() -> Bool {
        let micRestored = queue.sync { () -> Bool in
            endVoiceSession(aborted: false)
            _ = discardTap()
            return restoreMicrophoneSynchronously(maxRetries: Self.shutdownMicRestoreMaxRetries)
        }
        io.shutdown()
        return micRestored
    }

    func atvvAudioFrame(_ frame: Data, sync: (predictor: Int16, stepIndex: Int)?) {
        guard sessionActive else { return }
        if pendingMicSwitch || pendingTrigger {
            let context = pendingTrigger ? resolveTriggerContext() : nil
            let decision = context.map { tapSession.press($0, nowNs: nowNs()) }
            if pendingMicSwitch && (decision?.canSwitchMic ?? true) {
                restoreWork?.cancel()
                restoreWork = nil
                if io.engageMic(micDeviceName) {
                    micEngaged = true
                    log("默认麦克风 → \(micDeviceName)")
                } else {
                    log("切换默认麦克风失败（未找到 \(micDeviceName)*，未装虚拟声卡？）")
                }
            }
            pendingMicSwitch = false
            pendingTrigger = false
            if let decision { trigger(decision, processID: context?.processID) }
        }
        guard sessionRoutedRemoteAudio else { return }
        if let sync {
            decoder.reset(predictor: sync.predictor, stepIndex: sync.stepIndex)
        }
        sink.write(post.process(decoder.decode(frame)))
    }

    private func onQueue(_ body: @escaping () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            body()
        } else {
            queue.async(execute: body)
        }
    }

    private func armTapTimeout() {
        tapTimeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.tapTimeout = nil
            self.endVoiceSession(aborted: true)
            _ = self.discardTap()
            self.restoreMicrophone(allowRetry: true)
            log("单击录音已超时，清理 MiRemote 会话")
        }
        tapTimeout = work
        schedule(.seconds(TapVoiceSession.timeoutSeconds), work)
    }

    private func armStopTimeout(for expectedSessionID: UInt64) {
        stopTimeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.sessionActive, self.sessionID == expectedSessionID else { return }
            self.stopTimeout = nil
            self.endVoiceSession(aborted: true)
            log("单击结束未收到 STOP，已自动收尾语音流")
        }
        stopTimeout = work
        schedule(Self.stopTailTimeout, work)
    }

    private func trigger(_ decision: TapVoiceSession.Press, processID: pid_t?) {
        switch decision {
        case .ignored:
            return
        case .blockedByForeground:
            log("单击录音仍绑定发起 App，请切回后再按语音键")
            return
        case .startTap(let config, let token):
            startTapTrigger(config, processID: processID, token: token, isStop: false)
        case .stopTap(let config, let token):
            startTapTrigger(config, processID: processID, token: token, isStop: true)
        case .other(let config):
            beginTrigger(config, processID: processID, isTapStop: false, isValid: { true }) { _ in }
            triggered = true
        }
    }

    private func startTapTrigger(_ config: VoiceTriggerConfig, processID: pid_t?,
                                 token: UInt64, isStop: Bool) {
        let pressSessionID = sessionID
        tapRequestGate.activate(token)
        beginTrigger(config, processID: processID, isTapStop: isStop,
                     isValid: { [tapRequestGate] in tapRequestGate.isActive(token) }) { [weak self] result in
            self?.onQueue {
                self?.handleTapResult(token: token, result: result, pressSessionID: pressSessionID)
            }
        }
    }

    private func handleTapResult(token: UInt64, result: VoiceTriggerBeginResult, pressSessionID: UInt64) {
        tapRequestGate.clear(token)
        switch tapSession.confirm(token: token, result: result) {
        case .started:
            // 超时从开始键实际发出后开始，遥控器漏发 STOP 也能清理。
            armTapTimeout()
            if sessionActive && sessionID == pressSessionID {
                triggered = true
            } else {
                io.end(true)
            }
        case .startRejected(let needsRelease):
            if needsRelease {
                io.end(false)
            }
            restoreMicrophone(allowRetry: true)
            if sessionActive && sessionID == pressSessionID {
                if sessionRoutedRemoteAudio {
                    sink.streamAborted()
                    sessionRoutedRemoteAudio = false
                }
                armStopTimeout(for: pressSessionID)
            }
        case .stopped:
            tapTimeout?.cancel()
            tapTimeout = nil
            io.end(false)
            // 1.2 秒窗口从结束键实际发出后开始计算，避免被切换输入法耗时吞掉。
            scheduleMicrophoneRestore()
            if sessionActive && sessionID == pressSessionID {
                armStopTimeout(for: pressSessionID)
            }
        case .stopRejected(let needsRelease):
            if needsRelease {
                io.end(true)
            }
            log(needsRelease ? "单击结束快捷键发键失败，已补松并保留原会话" : "单击结束快捷键被前台切换拦截，保留原会话")
            if sessionActive && sessionID == pressSessionID {
                armStopTimeout(for: pressSessionID)
            }
        case .stale:
            return
        }
    }

    private func beginTrigger(_ config: VoiceTriggerConfig, processID: pid_t?,
                              isTapStop: Bool, isValid: @escaping () -> Bool,
                              completion: @escaping (VoiceTriggerBeginResult) -> Void) {
        let request = VoiceTriggerRequest(
            context: VoiceTriggerContext(processID: processID, config: config),
            isTapStop: isTapStop,
            isValid: isValid,
            currentProcess: { [resolveTriggerContext] in resolveTriggerContext().processID }
        )
        io.begin(request, completion)
    }
}

// MARK: - M2 按键映射接线

final class KeyMapperApp: MappingEngineDelegate {
    let runner = ActionRunner()
    var engine: MappingEngine!
    let verbose: Bool

    /// GUI 状态反馈钩子。
    var onLayerChanged: ((Int) -> Void)?
    let inputGate = KeyInputGate(permissionsGranted: KeyInputService.permissionsGranted)
    /// 原始按键事件，用于 GUI 按键高亮与识别。
    var onButtonEvent: ((ButtonEvent) -> Void)?
    var onInputClosed: (() -> Void)?
    var onActiveApplication: ((String?) -> Void)?

    /// 最近一个「非本进程」的前台应用（防止本 App 自己的设置窗口污染 per-app profile）。
    private(set) var lastExternalApplication: NSRunningApplication?

    /// 外部 App 的 MRU 栈（最新在前，最多 3 个；[0]=当前前台，[1]=上一个）。
    /// 主线程维护（NSWorkspace 通知在主线程投递）；App 轮盘 UI 直接读，
    /// `app_mru_back` 动作经主线程走 activateMRUBack()。
    private(set) var mruExternalApplications: [NSRunningApplication] = []
    /// 窗口级 MRU（选择器排序 / 全局窗口切换用），主线程维护。
    let windowMRU = WindowMRU()
    private static let mruCapacity = 5   // App 轮盘容量（五大 App 目标，DESIGN §3.1b）

    /// MRU 压栈纯逻辑（自测覆盖）：去重后插到栈顶，截断到 cap。
    static func mruPush(_ stack: [String], _ id: String, cap: Int = mruCapacity) -> [String] {
        var next = stack.filter { $0 != id }
        next.insert(id, at: 0)
        if next.count > cap { next.removeLast(next.count - cap) }
        return next
    }

    /// MRU 回切目标纯逻辑（自测覆盖）：栈顶是当前前台，目标 = 第一个非当前项。
    static func mruBackTarget(_ stack: [String], current: String?) -> String? {
        stack.first { $0 != current }
    }

    private func pushMRU(_ app: NSRunningApplication) {
        mruExternalApplications.removeAll {
            $0.processIdentifier == app.processIdentifier || $0.isTerminated
        }
        mruExternalApplications.insert(app, at: 0)
        if mruExternalApplications.count > Self.mruCapacity {
            mruExternalApplications.removeLast(mruExternalApplications.count - Self.mruCapacity)
        }
    }

    /// `app_mru_back`：切到上一个外部 App（栈里第一个非当前前台且仍存活的）。主线程调用。
    func activateMRUBack() {
        let currentPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard let target = mruExternalApplications.first(where: {
            !$0.isTerminated && $0.processIdentifier != currentPid
        }) else {
            log("app_mru_back：无可回切的上一个 App")
            return
        }
        WindowSwitcher.activateApplication(target)
    }

    /// 前台切换 observer token：stop/deinit 时移除，防旧服务泄漏与回调叠加。
    private var activateObserver: NSObjectProtocol?
    private let mruProviderOwner = UUID()
    private var invalidated = false

    init(config: MappingConfig, verbose: Bool) {
        self.verbose = verbose
        engine = MappingEngine(config: config, runner: runner, delegate: self, inputGate: inputGate)
        runner.onMacroModeChange = { [weak engine] in engine?.cancelMouseScroll() }
        // 启动时用当前前台 app seed（忽略自己）。
        let myPid = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != myPid {
            lastExternalApplication = front
            pushMRU(front)
            engine.setActiveProfile(front.bundleIdentifier)
            onActiveApplication?(front.bundleIdentifier)
        }
        WindowSwitcher.setMRUProvider(owner: mruProviderOwner) { [weak self] in self?.windowMRU.snapshot() ?? [] }
        if Thread.isMainThread {
            windowMRU.start()
        } else {
            DispatchQueue.main.async { [windowMRU] in windowMRU.start() }
        }
        // 前台 app 变化 → 自动切 profile。忽略本进程（设置窗口拿到前台不改 profile）。
        activateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            if app.processIdentifier == myPid {
                self.engine.cancelMouseScroll()
                return
            }
            self.lastExternalApplication = app
            self.pushMRU(app)
            self.windowMRU.noteFocusedWindow(of: app)
            self.engine.setActiveProfile(app.bundleIdentifier)
            self.onActiveApplication?(app.bundleIdentifier)
        }
    }

    /// 服务停止时显式解除通知订阅（closure observer 强持有直至 remove）。
    func invalidate() {
        guard !invalidated else { return }
        invalidated = true
        if let activateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activateObserver)
        }
        activateObserver = nil
        if Thread.isMainThread {
            windowMRU.stop()
        } else {
            let mru = windowMRU
            DispatchQueue.main.async { mru.stop() }
        }
        WindowSwitcher.clearMRUProvider(owner: mruProviderOwner)
    }

    deinit { invalidate() }

    func hidLog(_ message: String) { if verbose { log("HID \(message)") } }
    func hidButton(_ event: ButtonEvent) {
        if verbose { log("KEY \(event.key.rawValue) \(event.isDown ? "↓" : "↑")") }
        // M5 v2：Home 长按教程浮层改走引擎的 hold=.overlay("tutorial") 常规路径，
        // 浮层打开后由 uiCapture 捕获后续按键（含再按 Home 关闭）。
        engine.handle(event)
    }

    func mappingLog(_ message: String) { if verbose { log("MAP \(message)") } }
    func layerChanged(_ layer: Int) {
        log("层 → \(layer)")
        onLayerChanged?(layer)
    }
}

/// 主线程写配置/前台 App，蓝牙队列读；用锁隔离跨线程状态。
private final class VoiceRuleStore: @unchecked Sendable {
    private let lock = NSLock()
    private var rules: [String: VoiceTriggerRule]?
    private var bundleID: String?
    private var processID: pid_t?

    func update(config: MappingConfig) {
        lock.withLock { rules = config.voiceProfiles }
    }

    func update(application: NSRunningApplication?) {
        lock.withLock {
            processID = application?.processIdentifier
            if let application, application.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                bundleID = application.bundleIdentifier
            }
        }
    }

    func resolve(perApp: Bool, fallback: VoiceTriggerConfig) -> VoiceTriggerContext {
        lock.withLock {
            let config = perApp ? VoiceTriggerRouting.resolve(rules, bundleID: bundleID) : fallback
            return VoiceTriggerContext(processID: processID, config: config)
        }
    }
}

// MARK: - 服务容器（CLI/GUI 共用的接线）

/// 一次性组装语音链路 + 按键映射链路，start/stop 生命周期成对。
/// GUI 与 CLI 共用；差异只在 Options 与事件钩子。
final class AppServices {

    struct Options {
        var outputName: String? = "BlackHole 2ch"
        /// CLI --output 显式给过（显式值优先于 config settings.voiceOutputDevice）。
        var outputExplicit = false
        /// CLI --trigger-key/--trigger-mode/--ime 的覆盖记录（nil=未给 → 用配置或内置默认）。
        var cliTriggerKey: String?
        var cliTriggerMode: String?
        var cliIMEGiven = false
        var cliIME: String?
        var wavPath: String?
        var gainDB: Double = 0
        var verbose = false
        var switchInput = true
        var doubao = false
        var keys = false
        /// GUI 开启；CLI 保留 --trigger-key/--trigger-mode/--ime 的全局覆盖行为。
        var perAppVoiceRouting = false
        var configPath: String?
        /// GUI 附加：电平表 sink
        var levelSink: PCMSink?
    }

    let options: Options
    let voiceApp: VoiceBridgeApp
    let bridge: ATVVBridge
    let health = HealthMonitor()
    /// 等待批准提醒：本地 socket 收 Claude Code hook 事件（GUI/CLI 服务模式都监听），并持久化 inbox.json。
    let eventListener = EventListener(inboxPath: EventListener.inboxPath())
    /// GUI 模式挂载的轻量提示条回调（主线程调用）。
    var onToast: ((String) -> Void)?
    /// GUI 模式挂载的 JEV 语音/文字指令浮窗入口（主线程调用）。
    var onJevCommandPanel: (() -> Void)?
    private(set) var keyMapper: KeyMapperApp?
    private var keyInput: KeyInputService?
    private(set) var started = false
    private let voiceRuleStore = VoiceRuleStore()
    /// 睡眠与唤醒订阅由 stop 移除。
    private var workspaceObservers: [NSObjectProtocol] = []
    private var exitSignals: [DispatchSourceSignal] = []
    private var fallbackVisitedIDs: Set<String> = []

    /// 启动期语音触发三级合并（纯函数，供自测）：内置默认 ← 配置 global 规则 ← CLI 标志。
    /// cliIME 双层 Optional：nil=CLI 未给；.some(nil)=--ime none（不切输入法）；.some(v)=指定前缀。
    static func startupVoiceTriggerConfig(globalRule: VoiceTriggerRule?,
                                          cliKey: String?, cliMode: String?,
                                          cliIME: String??) -> VoiceTriggerConfig {
        var cfg = VoiceTriggerRouting.resolve(globalRule.map { ["global": $0] }, bundleID: nil)
        if let cliKey, VoiceTriggerConfig.keyTable[cliKey] != nil { cfg.keyName = cliKey }
        if let cliMode, let mode = VoiceTriggerConfig.Mode(rawValue: cliMode) { cfg.mode = mode }
        if let cliIME { cfg.imeBundlePrefix = cliIME }
        return cfg
    }

    init(options: Options) {
        // 启动早期只读预载配置：settings 覆盖项（VID/PID、声卡名、终端白名单）
        // 与 voiceProfiles.global 需要在各引擎构建前生效。文件缺失/坏损 → 全部内置默认。
        let preloaded = ConfigStore.loadIfExists(at: options.configPath)
        let settings = preloaded?.settings ?? MappingConfig.Settings()
        RemoteIdentity.configure(vendorID: settings.remoteVendorID,
                                 productID: settings.remoteProductID)
        FocusInput.extraTerminalBundles = Set(settings.terminalApps ?? [])
        var options = options
        if !options.outputExplicit, let dev = settings.voiceOutputDevice {
            options.outputName = dev
        }
        let triggerConfig = Self.startupVoiceTriggerConfig(
            globalRule: preloaded?.voiceProfiles?["global"],
            cliKey: options.cliTriggerKey,
            cliMode: options.cliTriggerMode,
            cliIME: options.cliIMEGiven ? .some(options.cliIME) : nil)
        self.options = options
        voiceApp = VoiceBridgeApp(outputName: options.outputName,
                                  wavPath: options.wavPath,
                                  gainDB: options.gainDB,
                                  verbose: options.verbose,
                                  switchInput: options.switchInput,
                                  doubao: options.doubao,
                                  micDeviceName: settings.voiceOutputDevice ?? "BlackHole",
                                  extraSink: options.levelSink)
        bridge = ATVVBridge(delegate: voiceApp, queue: voiceApp.queue)
        let perAppVoiceRouting = options.keys && options.perAppVoiceRouting
        voiceApp.resolveTriggerContext = { [voiceRuleStore] in
            voiceRuleStore.resolve(perApp: perAppVoiceRouting, fallback: triggerConfig)
        }
        health.log = { log("健康 \($0)") }
        voiceApp.onConnection = { [weak health] connected, _ in
            health?.setBLEConnected(connected)
        }
    }

    /// 启动全部服务（幂等）。keys 链路仅在 options.keys 时启动。
    func start() {
        guard !started else { return }
        started = true
        exitSignals = [SIGINT, SIGTERM, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in
                exit(self?.stop() == false ? EXIT_FAILURE : EXIT_SUCCESS)
            }
            source.resume()
            return source
        }
        let workspace = NSWorkspace.shared
        workspaceObservers.append(workspace.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil
        ) { [weak voiceRuleStore] note in
            let application = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            voiceRuleStore?.update(application: application)
        })
        voiceRuleStore.update(application: workspace.frontmostApplication)
        if options.keys {
            let config = loadOrCreateConfig(at: options.configPath)
            voiceRuleStore.update(config: config)
            let km = KeyMapperApp(config: config, verbose: options.verbose)
            // app_mru_back 动作出口：切到 MRU 栈里的上一个外部 App（P6 核心侧）。
            ActionRunner.onAppMRUBack = { [weak km] in km?.activateMRUBack() }
            ActionRunner.onJevNextPending = { [weak self] in self?.handleJevNextPending() }
            ActionRunner.onJevVoiceCommand = { [weak self] in self?.handleJevVoiceCommand() }
            let input = KeyInputService(target: km, health: health)
            keyMapper = km
            keyInput = input
            health.setKeysEnabled(true)
            km.engine.onSuspendChanged = { [weak input, weak health] suspended in
                health?.setSuspended(suspended)
                DispatchQueue.main.async { input?.setSuspended(suspended) }
            }
            let wsnc = NSWorkspace.shared.notificationCenter
            workspaceObservers.append(wsnc.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak input] _ in
                input?.setSleeping(false)
            })
            workspaceObservers.append(wsnc.addObserver(
                forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak input] _ in
                input?.setSleeping(true)
            })
            workspaceObservers.append(wsnc.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: nil) { [weak km] _ in
                km?.engine.cancelMouseScroll()
            })
            input.start()
        }
        eventListener.log = { log("EVENT \($0)") }
        eventListener.onEvent = { event in
            AgentNotifier.notify(event) { log("EVENT \($0)") }
        }
        eventListener.start()
        health.startPeriodicChecks()
        log("启动，输出设备: \(options.outputName ?? "系统默认")\(options.wavPath.map { "，WAV: \($0)" } ?? "")")
        bridge.start()
    }

    /// 停止并恢复系统状态（HID 映射恢复、语音断开、shell 进程组清扫）。幂等。
    @discardableResult
    func stop() -> Bool {
        guard started else { return true }
        started = false
        keyMapper?.runner.disableMouseScroll()
        keyMapper?.engine.cancelMouseScroll()
        let restored = keyInput?.stop() ?? true
        for source in exitSignals {
            source.cancel()
            signal(Int32(source.handle), SIG_DFL)
        }
        exitSignals.removeAll()
        eventListener.stop()
        health.stop()
        // 先同步排空 ATVV 队列，再从生命周期线程收尾 VoiceBridgeApp；否则首帧回调
        // 可在 forceEnd 之后重新 begin，CLI 紧接 exit 时还会截断 BLE teardown。
        bridge.stopAndWait()
        let micRestored = voiceApp.forceEndSessionIfActive()   // 同步松触发键、还原输入法/麦克风
        // observer / 回调解除：旧服务对象可释放，重新 start 不叠加回调。
        let wsnc = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach { wsnc.removeObserver($0) }
        workspaceObservers.removeAll()
        keyMapper?.invalidate()
        ActionRunner.onAppMRUBack = nil
        ActionRunner.onJevNextPending = nil
        ActionRunner.onJevVoiceCommand = nil
        // shell 动作派生的活动进程组：TERM→KILL 清扫，超时承诺随服务生命周期兑现。
        ShellProcessRegistry.shared.terminateAll()
        if !micRestored {
            log("服务停止完成，但默认输入设备未能恢复")
        }
        log("服务已停止")
        return restored && micRestored
    }

    /// 热加载映射配置（UI 写回 config.json 后调用）。
    /// settings 里的 VID/PID、声卡名改动需重启进程生效（引擎构建期绑定）；终端白名单即刻生效。
    func applyConfig(_ config: MappingConfig) {
        FocusInput.extraTerminalBundles = Set(config.settings.terminalApps ?? [])
        voiceRuleStore.update(config: config)
        keyMapper?.engine.setConfig(config)
    }

    /// 暂停/恢复遥控（UI 菜单栏面板的暂停 toggle 入口）。幂等。
    func setRemoteSuspended(_ suspended: Bool) {
        if suspended { keyInput?.setSuspended(true) }
        keyMapper?.engine.setSuspended(suspended)
    }

    /// 只读：遥控是否处于暂停态（按键服务未启动时视为未暂停）。
    var isRemoteSuspended: Bool { keyMapper?.engine.isSuspended ?? false }

    func reinstallMapping(completion: @escaping (Bool) -> Void) {
        guard let keyInput else { completion(false); return }
        keyInput.repairMapping(completion: completion)
    }

    func runRepair(completion: @escaping (RepairReport) -> Void) {
        let before = health.sourcesSnapshot
        guard before.keysEnabled, !before.suspended else {
            completion(HealthMonitor.runRepair(runtime: before))
            return
        }
        reinstallMapping { verified in
            completion(HealthMonitor.runRepair(runtime: before) { verified })
        }
    }

    // MARK: - JEV / Inbox Hub 动作处理

    private func handleJevNextPending() {
        let current = currentOrcaWorktree()
        // 用户已在当前工作区查看，先清掉当前工作区的积压通知，保证第一下就切到下一个工作区
        if current.id != nil || current.path != nil {
            eventListener.markReviewedForWorktree(id: current.id, path: current.path)
        }
        if let item = eventListener.nextPending(excludingWorktreeID: current.id, excludingPath: current.path) {
            eventListener.markReviewed(session: item.session)
            let dirName = item.cwd.isEmpty ? item.session : (item.cwd as NSString).lastPathComponent
            log("JEV 跳转下一待处理会话：\(dirName) (\(item.kind.rawValue))")
            DispatchQueue.main.async { [weak self] in
                self?.onToast?("前往：\(dirName)")
            }
            guard !item.cwd.isEmpty else { return }
            let targetSelector = item.cwd.hasPrefix("/") ? "path:\(item.cwd)" : "id:\(item.cwd)"
            activateOrcaWorktree(selector: targetSelector)
            return
        }

        // Inbox 为空时兜底：直查 Orca 具体活跃窗口（含 Antigravity/终端标签页及未读 Worktree，按最新时间倒序）
        if let fallback = nextOrcaFallbackTarget(currentID: current.id) {
            log("Inbox 为空，兜底切到 Orca 活跃窗口：\(fallback.label)")
            DispatchQueue.main.async { [weak self] in
                self?.onToast?("前往：\(fallback.label)")
            }
            if fallback.isTerminal {
                activateOrcaTerminal(handle: fallback.id)
            } else {
                activateOrcaWorktree(selector: "id:\(fallback.id)")
            }
            return
        }

        log("Inbox 为空，且 Orca 无未读或运行中工作区")
        DispatchQueue.main.async { [weak self] in
            self?.onToast?("Inbox 已清空")
        }
    }

    private func runOrcaJSON(_ args: [String]) -> [String: Any]? {
        let orcaBin = "/Applications/Orca.app/Contents/Resources/bin/orca"
        guard FileManager.default.isExecutableFile(atPath: orcaBin) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: orcaBin)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { return nil }
            return try JSONSerialization.jsonObject(with: data) as? [String: Any]
        } catch {
            return nil
        }
    }

    private func currentOrcaWorktree() -> (id: String?, path: String?) {
        let wt = (runOrcaJSON(["worktree", "current", "--json"])?["result"] as? [String: Any])?["worktree"] as? [String: Any]
        return (wt?["id"] as? String, wt?["path"] as? String)
    }

    private func activateOrcaWorktree(selector: String) {
        runOrcaActivateAndFocus(["worktree", "activate", "--worktree", selector])
    }

    private func activateOrcaTerminal(handle: String) {
        runOrcaActivateAndFocus(["terminal", "switch", "--terminal", handle])
    }

    private func runOrcaActivateAndFocus(_ args: [String]) {
        let orcaBin = "/Applications/Orca.app/Contents/Resources/bin/orca"
        let executable = FileManager.default.isExecutableFile(atPath: orcaBin) ? orcaBin : "/usr/bin/env"
        let finalArgs = executable == orcaBin ? args : ["orca"] + args
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = finalArgs
        do {
            try p.run()
            p.waitUntilExit()
        } catch {
            log("调用 orca 切窗失败：\(error)")
        }
        // 激活 Orca 前台窗口并安全聚焦对话输入框 / TUI 终端
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.stablyai.orca") {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.45) {
                    FocusInput.perform()
                }
            }
        }
    }

    private func nextOrcaFallbackTarget(currentID: String? = nil) -> (isTerminal: Bool, id: String, label: String)? {
        // 并行拉取 current / worktree list / terminal list，减少电源键切窗延迟
        var activeID = currentID
        var listRoot: [String: Any]?
        var termRoot: [String: Any]?
        let group = DispatchGroup()
        if activeID == nil {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                activeID = self.currentOrcaWorktree().id
                group.leave()
            }
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            listRoot = self.runOrcaJSON(["worktree", "list", "--limit", "100", "--json"])
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            termRoot = self.runOrcaJSON(["terminal", "list", "--include-visual-layouts", "--limit", "100", "--json"])
            group.leave()
        }
        group.wait()

        guard let result = listRoot?["result"] as? [String: Any],
              let worktrees = result["worktrees"] as? [[String: Any]] else {
            return nil
        }

        let tRes = termRoot?["result"] as? [String: Any]
        let terms = tRes?["terminals"] as? [[String: Any]] ?? []
        let layouts = tRes?["visualLayouts"] as? [[String: Any]] ?? []

        // 从 visualLayouts 提取真实标签名，以及当前工作区正在聚焦的 activeTabId
        var tabTitles: [String: String] = [:]
        var activeTabIDs: Set<String> = []
        func walkLayout(_ node: Any, inActiveWorktree: Bool) {
            if let arr = node as? [Any] {
                for item in arr { walkLayout(item, inActiveWorktree: inActiveWorktree) }
            } else if let dict = node as? [String: Any] {
                let isCurrWT = inActiveWorktree || ((dict["worktreeId"] as? String) == activeID && activeID != nil)
                if isCurrWT, let activeTab = dict["activeTabId"] as? String, !activeTab.isEmpty {
                    activeTabIDs.insert(activeTab)
                }
                if let root = dict["root"] { walkLayout(root, inActiveWorktree: isCurrWT) }
                if let tabs = dict["tabs"] as? [[String: Any]] {
                    for tab in tabs {
                        if let tid = tab["tabId"] as? String,
                           let title = (tab["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !tid.isEmpty, !title.isEmpty {
                            tabTitles[tid] = title
                        }
                    }
                }
                if let children = dict["children"] { walkLayout(children, inActiveWorktree: isCurrWT) }
            }
        }
        walkLayout(layouts, inActiveWorktree: false)

        var worktreeByID: [String: [String: Any]] = [:]
        for w in worktrees where !(w["isArchived"] as? Bool ?? false) {
            if let wid = w["id"] as? String, !wid.isEmpty {
                worktreeByID[wid] = w
            }
        }

        struct Candidate {
            let isTerminal: Bool
            let id: String
            let label: String
            let urgent: Bool
            let lastAt: Int64
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let recentWindowMs: Int64 = 24 * 3600 * 1000
        var items: [Candidate] = []
        var coveredWorktrees: Set<String> = []

        for t in terms {
            guard let handle = t["handle"] as? String, !handle.isEmpty,
                  !(t["orphaned"] as? Bool ?? false),
                  let wid = t["worktreeId"] as? String, !wid.isEmpty, wid != "global-floating-terminal",
                  let tabID = t["tabId"] as? String, let tabTitle = tabTitles[tabID],
                  let wt = worktreeByID[wid] else { continue }

            // 跳过当前正在看的那一个标签页，保证第一下就切到别的窗口
            if activeTabIDs.contains(tabID) {
                continue
            }

            let unread = wt["isUnread"] as? Bool ?? false
            let status = (wt["workspaceStatus"] as? String ?? "").lowercased()
            let isUrgent = unread || status == "waiting" || status == "blocked" || status == "needs-input"
            let lastOut = (t["lastOutputAt"] as? NSNumber)?.int64Value ?? 0
            let wtLastAct = (wt["lastActivityAt"] as? NSNumber)?.int64Value ?? 0
            // 部分刚打开或无新输出的标签页 lastOutputAt 为空，回退参考所属工作区 24h 活跃时间
            let effectiveAt = lastOut > 0 ? lastOut : wtLastAct
            let isRecent = effectiveAt > 0 && (nowMs - effectiveAt) <= recentWindowMs
            guard isUrgent || isRecent else { continue }

            coveredWorktrees.insert(wid)
            let wtName = (wt["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? ((wt["path"] as? String).map { ($0 as NSString).lastPathComponent })
                ?? wid
            let rawTitle = (t["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = tabTitle != rawTitle ? tabTitle : "\(wtName) · \(tabTitle)"
            items.append(Candidate(isTerminal: true, id: handle, label: label, urgent: isUrgent, lastAt: effectiveAt))
        }

        // 补充没有终端但亮小铃铛/等待输入的工作区（如原生对话窗口）
        for (wid, wt) in worktreeByID where wid != activeID && !coveredWorktrees.contains(wid) {
            let unread = wt["isUnread"] as? Bool ?? false
            let status = (wt["workspaceStatus"] as? String ?? "").lowercased()
            let isUrgent = unread || status == "waiting" || status == "blocked" || status == "needs-input"
            guard isUrgent else { continue }
            let lastAct = (wt["lastActivityAt"] as? NSNumber)?.int64Value ?? 0
            let label = (wt["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? ((wt["path"] as? String).map { ($0 as NSString).lastPathComponent })
                ?? wid
            items.append(Candidate(isTerminal: false, id: wid, label: label, urgent: true, lastAt: lastAct))
        }

        let ordered = items.sorted {
            if $0.urgent != $1.urgent { return $0.urgent && !$1.urgent }
            return $0.lastAt > $1.lastAt
        }
        guard !ordered.isEmpty else { return nil }

        var picked = ordered.first { !fallbackVisitedIDs.contains($0.id) }
        if picked == nil {
            fallbackVisitedIDs.removeAll()
            picked = ordered.first
        }
        guard let target = picked else { return nil }
        fallbackVisitedIDs.insert(target.id)
        return (target.isTerminal, target.id, target.label)
    }

    private func handleJevVoiceCommand() {
        if let openPanel = onJevCommandPanel {
            DispatchQueue.main.async {
                openPanel()
            }
            return
        }
        log("JEV 浮窗未挂载，已触发本地提示")
        DispatchQueue.main.async { [weak self] in
            self?.onToast?("JEV 语音指令")
        }
    }
}
