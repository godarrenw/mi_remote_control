import Foundation
import Carbon
import CoreGraphics

/// 通用语音触发器：把"遥控器语音键按下/松开"翻译成目标语音工具的热键动作。
/// 覆盖常见语音转文字工具的三种触发模式：
///   hold   按住说话（按下=keyDown，松开=keyUp）——Typeless/superwhisper 类
///   tap    单击开、再击关——豆包"按一下开始长录音"设置
///   double 双击开、单击关——豆包默认设置
/// 可选先切输入法（豆包是 IME 需要切；独立 app 传 nil）。
/// 需要「辅助功能」权限（合成 CGEvent）。
struct VoiceTriggerConfig: Equatable {
    enum Mode: String { case hold, tap, double }

    var keyName: String = "right_option"
    var mode: Mode = .hold
    var imeBundlePrefix: String? = "com.bytedance.inputmethod"

    /// 键名 → (keycode, 修饰 flag, IOKit 左右设备位)。普通键两项为 nil。
    static let keyTable: [String: (CGKeyCode, CGEventFlags?, UInt64?)] = [
        "left_option":  (58, .maskAlternate, 0x20),
        "right_option": (61, .maskAlternate, 0x40),
        "left_cmd":     (55, .maskCommand,   0x08),
        "right_cmd":    (54, .maskCommand,   0x10),
        "left_shift":   (56, .maskShift,     0x02),
        "right_shift":  (60, .maskShift,     0x04),
        "left_ctrl":    (59, .maskControl,   0x01),
        "right_ctrl":   (62, .maskControl,   0x2000),
        "fn":           (63, .maskSecondaryFn, nil),
        "f5":           (96, nil, nil),
        "f13":          (105, nil, nil),
    ]
}

/// 按前台 App 选择语音触发规则；无覆盖项时继承全局，坏值安全回退。
enum VoiceTriggerRouting {
    static func resolve(_ rules: [String: VoiceTriggerRule]?, bundleID: String?) -> VoiceTriggerConfig {
        let fallback = VoiceTriggerRule()
        let rule = bundleID.flatMap { rules?[$0] } ?? rules?["global"] ?? fallback
        let key = VoiceTriggerConfig.keyTable[rule.keyName] == nil ? fallback.keyName : rule.keyName
        let mode = VoiceTriggerConfig.Mode(rawValue: rule.mode) ?? .hold
        return VoiceTriggerConfig(keyName: key, mode: mode, imeBundlePrefix: rule.imeBundlePrefix)
    }
}

struct VoiceTriggerContext: Equatable {
    let processID: pid_t?
    let config: VoiceTriggerConfig
}

/// CGEvent 热键是全局发送的。用发起进程识别会话，避免把结束热键发给另一个 App。
struct TapVoiceSession {
    static let timeoutSeconds = 60
    private static let debounceNs: UInt64 = 250_000_000

    enum Press: Equatable {
        case startTap(VoiceTriggerConfig)
        case stopTap(VoiceTriggerConfig)
        case other(VoiceTriggerConfig)
        case ignored
        case blockedByForeground

        var config: VoiceTriggerConfig? {
            switch self {
            case .startTap(let config), .stopTap(let config), .other(let config): return config
            case .ignored, .blockedByForeground: return nil
            }
        }

        var canSwitchMic: Bool {
            switch self {
            case .startTap, .other: return true
            case .stopTap, .ignored, .blockedByForeground: return false
            }
        }
    }

    private var opener: VoiceTriggerContext?
    private var lastTap: (context: VoiceTriggerContext, atNs: UInt64)?

    var isOpen: Bool { opener != nil }

    mutating func press(_ current: VoiceTriggerContext, nowNs: UInt64) -> Press {
        if let opener, current.processID != opener.processID { return .blockedByForeground }
        let context = opener ?? current
        guard context.config.mode == .tap else { return .other(context.config) }
        if let lastTap, lastTap.context == context, nowNs &- lastTap.atNs < Self.debounceNs {
            return .ignored
        }
        lastTap = (context, nowNs)
        if opener != nil {
            opener = nil
            return .stopTap(context.config)
        }
        opener = context
        return .startTap(context.config)
    }

    mutating func reset() -> Bool {
        let wasOpen = isOpen
        self = TapVoiceSession()
        return wasOpen
    }
}

enum VoiceTrigger {

    private static var savedInputSource: TISInputSource?
    private static let queue = DispatchQueue(label: "com.miremote.voicetrigger")

    // MARK: - 输入法切换

    /// macOS 26 起，Text Input Source (TIS) API 会断言调用者位于主队列；
    /// 语音触发本身运行在专用串行队列，因此所有 TIS 调用都必须经这里切回主队列。
    private static func onMain<T>(_ body: () -> T) -> T {
        if Thread.isMainThread { return body() }
        return DispatchQueue.main.sync(execute: body)
    }

    private static func findInputSource(bundlePrefix: String) -> TISInputSource? {
        guard let list = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] else { return nil }
        for src in list {
            guard let ptr = TISGetInputSourceProperty(src, kTISPropertyBundleID) else { continue }
            let bundle = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
            if bundle.hasPrefix(bundlePrefix),
               let catPtr = TISGetInputSourceProperty(src, kTISPropertyInputSourceCategory) {
                let cat = Unmanaged<CFString>.fromOpaque(catPtr).takeUnretainedValue() as String
                if cat == (kTISCategoryKeyboardInputSource as String) { return src }
            }
        }
        return nil
    }

    private static func switchIMEIfNeeded(_ cfg: VoiceTriggerConfig) {
        guard let prefix = cfg.imeBundlePrefix else { return }
        let didSwitch = onMain {
            guard let target = findInputSource(bundlePrefix: prefix) else {
                let hint = "未找到目标输入法（\(prefix)*），跳过切换、触发键照常发送。可在 config.json 的 "
                    + "voiceProfiles.global.imeBundlePrefix 改成你的语音输入法前缀；独立语音 App 设为 null\n"
                FileHandle.standardError.write(hint.data(using: .utf8)!)
                return false
            }
            if savedInputSource == nil {
                savedInputSource = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
            }
            TISSelectInputSource(target)
            return true
        }
        if didSwitch { usleep(150_000) } // 在工作队列等待输入法完成切换，不阻塞主线程
    }

    /// IME 恢复任务的代际令牌：每次 begin 自增，作废前一会话在途的 4s 延迟恢复
    /// （否则旧恢复会在新会话中途切回旧输入法并清掉保存状态）。仅在 queue 上读写。
    private static var restoreGeneration = 0

    private static func restoreIMEIfNeeded() {
        guard savedInputSource != nil else { return }
        let gen = restoreGeneration
        queue.asyncAfter(deadline: .now() + 4.0) { // 等识别文本完全上屏再还原，过早切走会把语音条孤儿化
            guard gen == restoreGeneration else { return } // 新会话已开始，本次恢复作废
            onMain {
                if let saved = savedInputSource {
                    TISSelectInputSource(saved)
                    savedInputSource = nil
                }
            }
        }
    }

    // MARK: - 按键合成

    private static func post(down: Bool, config: VoiceTriggerConfig) {
        guard let (keycode, flag, deviceBit) = VoiceTriggerConfig.keyTable[config.keyName] else {
            FileHandle.standardError.write("未知触发键名: \(config.keyName)\n".data(using: .utf8)!)
            return
        }
        let src = CGEventSource(stateID: .hidSystemState)
        guard let ev = CGEvent(keyboardEventSource: src, virtualKey: keycode, keyDown: down) else { return }
        if let flag {
            // 修饰键的真实事件是 flagsChanged：按下=带修饰位，抬起=清空。
            // 直接发 keyDown/keyUp 型事件豆包等监听方看不见。
            ev.type = .flagsChanged
            var flags: CGEventFlags = []
            if down {
                flags.insert(flag)
                if let deviceBit { flags.insert(CGEventFlags(rawValue: deviceBit)) }
            }
            ev.flags = flags
        }
        ev.post(tap: .cghidEventTap)
    }

    private static func tap(_ cfg: VoiceTriggerConfig) {
        post(down: true, config: cfg)
        usleep(25_000)
        post(down: false, config: cfg)
    }

    // MARK: - 对外接口（异步，不阻塞 BLE queue）

    // hold 模式的抖动防护：
    // 遥控器语音键存在抖动（极短的 START/STOP 对），若如实转发会变成"Option 极短点按"，
    // 被豆包当成"单击=开始长录音"。两道防线：
    //  1) 松开去抖：收到 end 后等 250ms 再真正松键，期间来了新 begin 则合并（不重复按下）
    //  2) 最短按住：Option 至少按住 600ms 再松，避免落入"单击"判定
    private static var isDown = false
    private static var downAtNs: UInt64 = 0
    private static var releaseWork: DispatchWorkItem?
    private static let minHoldMs: UInt64 = 1000
    private static let releaseDebounceMs = 250
    /// 本次会话锁存的配置：keyDown 用哪份配置发出，keyUp 就必须用同一份对称释放。
    /// 快速重启语音时若切换了 App/触发键/模式，绝不能用新配置给旧键发 keyUp
    ///（否则旧 Option/Cmd 永久粘住）。仅在 queue 上读写。
    private static var sessionConfig: VoiceTriggerConfig?

    /// 遥控器语音键按下
    static func begin(_ context: VoiceTriggerContext, currentProcess: @escaping () -> pid_t?) {
        queue.async {
            let cfg = context.config
            restoreGeneration &+= 1          // 作废前一会话在途的 IME 延迟恢复
            releaseWork?.cancel()
            releaseWork = nil
            // 旧 hold 会话的键仍按着且配置已变：先用旧配置对称释放，再开新会话。
            if isDown, let old = sessionConfig, old != cfg {
                post(down: false, config: old)
                isDown = false
                sessionConfig = nil
            }
            switch cfg.mode {
            case .hold:
                if isDown { return } // 抖动合并：同配置仍按着，无需重按
                switchIMEIfNeeded(cfg)
                post(down: true, config: cfg)
                isDown = true
                sessionConfig = cfg
                downAtNs = DispatchTime.now().uptimeNanoseconds
            case .tap:
                switchIMEIfNeeded(cfg)
                // 输入法准备可能已等待一段时间，发全局事件前重新检查前台进程。
                guard currentProcess() == context.processID else {
                    restoreIMEIfNeeded()
                    return
                }
                sessionConfig = cfg
                tap(cfg)
            case .double:
                switchIMEIfNeeded(cfg)
                sessionConfig = cfg
                tap(cfg); usleep(80_000); tap(cfg)
            }
        }
    }

    /// 遥控器语音键松开
    static func end(keepTapOpen: Bool) {
        queue.async {
            guard let cfg = sessionConfig else { return }
            switch cfg.mode {
            case .hold:
                guard isDown else { return }
                let heldMs = (DispatchTime.now().uptimeNanoseconds - downAtNs) / 1_000_000
                let extraForMinHold = heldMs >= minHoldMs ? 0 : Int(minHoldMs - heldMs)
                let wait = max(extraForMinHold, releaseDebounceMs)
                let work = DispatchWorkItem {
                    post(down: false, config: cfg)
                    isDown = false
                    sessionConfig = nil
                    restoreIMEIfNeeded()
                }
                releaseWork = work
                queue.asyncAfter(deadline: .now() + .milliseconds(wait), execute: work)
            case .tap:
                sessionConfig = nil
                if !keepTapOpen { restoreIMEIfNeeded() }
            case .double:
                tap(cfg)
                sessionConfig = nil
                restoreIMEIfNeeded()
            }
        }
    }

    /// 外部工具可能已手动停止，清理时只回收 MiRemote 自己掌握的状态。
    static func cancel() {
        queue.async {
            if let saved = shutdownLocked() {
                _ = onMain { TISSelectInputSource(saved) }
            }
        }
    }

    /// 进程退出专用同步收尾：不等最短按住/去抖/IME 延迟，立即对称释放本会话
    /// 的 hold 触发键、关闭 double 会话并取回待恢复输入法。
    static func shutdown() {
        let inputSourceToRestore: TISInputSource?
        if Thread.isMainThread {
            // VoiceTrigger 队列里可能已有 begin 正在 main.sync 做 TIS 操作；主线程若
            // 直接 queue.sync 会互等。排入异步屏障并短暂泵主 RunLoop，直到清理完成。
            let done = DispatchSemaphore(value: 0)
            var result: TISInputSource?
            queue.async {
                result = shutdownLocked()
                done.signal()
            }
            while done.wait(timeout: .now()) != .success {
                _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
            }
            inputSourceToRestore = result
        } else {
            inputSourceToRestore = queue.sync { shutdownLocked() }
        }

        // 不可放在 queue 的同步区内：非主线程调用时 onMain 会形成互等。
        if let inputSourceToRestore {
            _ = onMain { TISSelectInputSource(inputSourceToRestore) }
        }
    }

    /// 仅在 VoiceTrigger queue 上调用。
    private static func shutdownLocked() -> TISInputSource? {
        restoreGeneration &+= 1
        releaseWork?.cancel()
        releaseWork = nil

        if let cfg = sessionConfig {
            switch cfg.mode {
            case .hold:
                if isDown { post(down: false, config: cfg) }
            case .tap:
                break
            case .double:
                tap(cfg)
            }
        }
        isDown = false
        sessionConfig = nil
        let source = savedInputSource
        savedInputSource = nil
        return source
    }
}
