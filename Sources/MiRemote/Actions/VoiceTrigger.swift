import Foundation
import Carbon
import CoreGraphics

/// 通用语音触发器：把"遥控器语音键按下/松开"翻译成目标语音工具的热键动作。
/// 覆盖常见语音转文字工具的三种触发模式：
///   hold   按住说话（按下=keyDown，松开=keyUp）——Typeless/superwhisper/八哥说按住
///   tap    单击开、再击关：一次物理按下只发一次单击，松开不再发
///   double 双击开、单击关：按下发双击开始，松开发单击结束——豆包默认设置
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

struct VoiceTriggerRequest {
    let context: VoiceTriggerContext
    let isTapStop: Bool
    let isValid: () -> Bool
    let currentProcess: () -> pid_t?

    init(context: VoiceTriggerContext,
         isTapStop: Bool = false,
         isValid: @escaping () -> Bool = { true },
         currentProcess: @escaping () -> pid_t?) {
        self.context = context
        self.isTapStop = isTapStop
        self.isValid = isValid
        self.currentProcess = currentProcess
    }
}

/// 异步发键完成结果：区分成功、未遗留按下态的失败，以及按下已发出但抬起失败需补松。
enum VoiceTriggerBeginResult: Equatable {
    case emitted
    case rejected
    case failedWithKeyDown
}

/// CGEvent 热键是全局发送的。用发起进程识别会话，避免把结束热键发给另一个 App。
struct TapVoiceSession {
    static let timeoutSeconds = 60
    private static let debounceNs: UInt64 = 250_000_000

    enum Press: Equatable {
        case startTap(VoiceTriggerConfig, token: UInt64)
        case stopTap(VoiceTriggerConfig, token: UInt64)
        case other(VoiceTriggerConfig)
        case ignored
        case blockedByForeground

        var config: VoiceTriggerConfig? {
            switch self {
            case .startTap(let config, _), .stopTap(let config, _), .other(let config): return config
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

    enum Confirmation: Equatable {
        case started
        case startRejected(needsRelease: Bool)
        case stopped
        case stopRejected(needsRelease: Bool)
        case stale
    }

    private struct LastTap: Equatable {
        let context: VoiceTriggerContext
        let atNs: UInt64
    }

    private enum Phase: Equatable {
        case idle
        case starting(context: VoiceTriggerContext, token: UInt64, previousTap: LastTap?)
        case open(context: VoiceTriggerContext)
        case stopping(context: VoiceTriggerContext, token: UInt64, previousTap: LastTap?)
    }

    private var phase: Phase = .idle
    private var lastTap: LastTap?
    private var nextToken: UInt64 = 0

    var isOpen: Bool { phase != .idle }

    mutating func press(_ current: VoiceTriggerContext, nowNs: UInt64) -> Press {
        switch phase {
        case .starting(let opener, _, _), .stopping(let opener, _, _):
            return current.processID != opener.processID ? .blockedByForeground : .ignored
        case .open(let opener):
            if current.processID != opener.processID { return .blockedByForeground }
            if let lastTap, lastTap.context == opener, nowNs &- lastTap.atNs < Self.debounceNs {
                return .ignored
            }
            let previousTap = lastTap
            lastTap = LastTap(context: opener, atNs: nowNs)
            nextToken &+= 1
            phase = .stopping(context: opener, token: nextToken, previousTap: previousTap)
            return .stopTap(opener.config, token: nextToken)
        case .idle:
            guard current.config.mode == .tap else { return .other(current.config) }
            if let lastTap, lastTap.context == current, nowNs &- lastTap.atNs < Self.debounceNs {
                return .ignored
            }
            let previousTap = lastTap
            lastTap = LastTap(context: current, atNs: nowNs)
            nextToken &+= 1
            phase = .starting(context: current, token: nextToken, previousTap: previousTap)
            return .startTap(current.config, token: nextToken)
        }
    }

    /// 异步触发线程回传实际发键结果后再落定锁存，避免因切输入法期间切走 App 导致状态错位。
    mutating func confirm(token: UInt64, result: VoiceTriggerBeginResult) -> Confirmation {
        switch phase {
        case .starting(let context, let expected, let previousTap) where expected == token:
            switch result {
            case .emitted:
                phase = .open(context: context)
                return .started
            case .rejected:
                phase = .idle
                lastTap = previousTap
                return .startRejected(needsRelease: false)
            case .failedWithKeyDown:
                phase = .idle
                lastTap = previousTap
                return .startRejected(needsRelease: true)
            }
        case .stopping(let context, let expected, let previousTap) where expected == token:
            switch result {
            case .emitted:
                phase = .idle
                return .stopped
            case .rejected:
                phase = .open(context: context)
                lastTap = previousTap
                return .stopRejected(needsRelease: false)
            case .failedWithKeyDown:
                phase = .open(context: context)
                lastTap = previousTap
                return .stopRejected(needsRelease: true)
            }
        default:
            return .stale
        }
    }

    mutating func reset() -> Bool {
        let wasOpen = isOpen
        phase = .idle
        lastTap = nil
        // 不重置 nextToken，避免清理前的在途回调撞上新会话令牌。
        return wasOpen
    }
}

/// 触发键的发送和收尾。单击会话的开关、进程绑定和去抖由 TapVoiceSession 管理。
struct VoiceTriggerStateMachine {
    enum Emission: Equatable {
        case none
        case keyDown
        case keyUp
        case tap
        case doubleTap
    }

    struct Action: Equatable {
        let config: VoiceTriggerConfig
        let emission: Emission
    }

    struct BeginResult: Equatable {
        let cleanupBeforeStart: Action?
        let emission: Emission
    }

    enum EndDecision: Equatable {
        case scheduleHoldRelease
        case emitAndRestore(Action)
        case emitOnly(Action)
        case restoreOnly
        case none
    }

    private enum Session: Equatable {
        case active(VoiceTriggerConfig)
        case pendingRelease(VoiceTriggerConfig)
    }

    private var session: Session?

    var isIdle: Bool { session == nil }

    mutating func begin(config: VoiceTriggerConfig) -> BeginResult {
        if case .active(let activeConfig) = session, activeConfig == config, config.mode != .tap {
            return BeginResult(cleanupBeforeStart: nil, emission: .none)
        }

        let cleanup = shutdown()
        session = .active(config)
        let emission: Emission = switch config.mode {
        case .hold: .keyDown
        case .tap: .tap
        case .double: .doubleTap
        }
        return BeginResult(cleanupBeforeStart: cleanup, emission: emission)
    }

    /// begin 在发键前取消或发键失败时回收状态；若按键已按下但抬起失败，保留松键收尾等待释放。
    mutating func rollbackBegin(keyRemainsDown: Bool) {
        guard case .active(let config) = session else { return }
        session = keyRemainsDown ? .pendingRelease(config) : nil
    }

    mutating func end(keepTapOpen: Bool) -> EndDecision {
        guard let session else { return .none }
        switch session {
        case .pendingRelease(let config):
            // 仅在抬起事件成功发送后再清除，避免补松失败时丢失待释放按键。
            if config.mode == .tap && keepTapOpen {
                return .emitOnly(Action(config: config, emission: .keyUp))
            }
            return .emitAndRestore(Action(config: config, emission: .keyUp))
        case .active(let config):
            switch config.mode {
            case .hold:
                return .scheduleHoldRelease
            case .tap:
                self.session = nil
                return !keepTapOpen && config.imeBundlePrefix != nil ? .restoreOnly : .none
            case .double:
                self.session = nil
                return .emitAndRestore(Action(config: config, emission: .tap))
            }
        }
    }

    /// 释放/收尾发键完成后的状态收敛：
    /// `.keyUp` 仅在发送成功时清除 `.pendingRelease`，失败则保留原配置待后续重试；
    /// `.tap` 若按下成功但抬起失败，转为 `.pendingRelease` 避免卡键。
    mutating func finishReleaseEmission(_ action: Action, result: VoiceTriggerExecutor.EmitResult) {
        switch action.emission {
        case .keyUp:
            if result == .succeeded {
                if case .pendingRelease(let config) = session, config == action.config {
                    session = nil
                }
            } else {
                session = .pendingRelease(action.config)
            }
        case .tap:
            if result == .failedWithKeyDown {
                session = .pendingRelease(action.config)
            }
        case .none, .keyDown, .doubleTap:
            break
        }
    }

    mutating func completeHoldRelease() -> Action? {
        guard case .active(let config) = session, config.mode == .hold else { return nil }
        return shutdown()
    }

    mutating func shutdown() -> Action? {
        guard let session else { return nil }
        self.session = nil
        switch session {
        case .pendingRelease(let config):
            return Action(config: config, emission: .keyUp)
        case .active(let config):
            switch config.mode {
            case .hold: return Action(config: config, emission: .keyUp)
            case .tap: return nil
            case .double: return Action(config: config, emission: .tap)
            }
        }
    }
}

/// 触发队列上单次 begin 的可执行核心，将 TIS/CGEvent 副作用注入以便单测覆盖取消、拒发与发键失败。
struct VoiceTriggerExecutor {
    enum Rejection: Equatable {
        case invalidated
        case foregroundMismatch
        case emitFailed
        case emitFailedWithKeyDown
    }

    enum EmitResult: Equatable {
        case succeeded
        case failedCleanly
        case failedWithKeyDown
    }

    enum Outcome: Equatable {
        case skipped
        case emitted(VoiceTriggerStateMachine.Emission)
        case rejected(Rejection, restoreIME: Bool)
    }

    enum EndOutcome: Equatable {
        case scheduleHoldRelease
        case completed
    }

    @discardableResult
    static func runEnd(
        machine: inout VoiceTriggerStateMachine,
        keepTapOpen: Bool,
        emit: (VoiceTriggerStateMachine.Emission, VoiceTriggerConfig) -> EmitResult,
        restoreIME: (VoiceTriggerConfig) -> Void,
        scheduleIMERestore: () -> Void
    ) -> EndOutcome {
        switch machine.end(keepTapOpen: keepTapOpen) {
        case .scheduleHoldRelease:
            return .scheduleHoldRelease
        case .emitAndRestore(let action):
            let result = emit(action.emission, action.config)
            machine.finishReleaseEmission(action, result: result)
            restoreIME(action.config)
            return .completed
        case .emitOnly(let action):
            let result = emit(action.emission, action.config)
            machine.finishReleaseEmission(action, result: result)
            return .completed
        case .restoreOnly:
            scheduleIMERestore()
            return .completed
        case .none:
            return .completed
        }
    }

    static func emit(
        _ emission: VoiceTriggerStateMachine.Emission,
        config: VoiceTriggerConfig,
        post: (_ down: Bool, _ config: VoiceTriggerConfig) -> Bool,
        sleep: (useconds_t) -> Void = { usleep($0) }
    ) -> EmitResult {
        func tap() -> EmitResult {
            guard post(true, config) else { return .failedCleanly }
            sleep(25_000)
            return post(false, config) ? .succeeded : .failedWithKeyDown
        }

        switch emission {
        case .none:
            return .failedCleanly
        case .keyDown:
            return post(true, config) ? .succeeded : .failedCleanly
        case .keyUp:
            return post(false, config) ? .succeeded : .failedCleanly
        case .tap:
            return tap()
        case .doubleTap:
            let first = tap()
            guard first == .succeeded else { return first }
            sleep(80_000)
            return tap()
        }
    }

    static func runBegin(
        machine: inout VoiceTriggerStateMachine,
        request: VoiceTriggerRequest,
        bumpRestoreGeneration: () -> Void,
        switchIME: (VoiceTriggerConfig) -> Void,
        restoreIME: (VoiceTriggerConfig) -> Void,
        emit: (VoiceTriggerStateMachine.Emission, VoiceTriggerConfig) -> EmitResult
    ) -> Outcome {
        guard request.isValid() else { return .rejected(.invalidated, restoreIME: false) }
        let cfg = request.context.config
        let result = machine.begin(config: cfg)
        if let cleanup = result.cleanupBeforeStart {
            _ = emit(cleanup.emission, cleanup.config)
            if cleanup.config.imeBundlePrefix != nil && cfg.imeBundlePrefix == nil {
                restoreIME(cleanup.config)
            }
        }
        guard result.emission != .none else { return .skipped }
        if cfg.imeBundlePrefix != nil {
            bumpRestoreGeneration()
            switchIME(cfg)
        }
        // 切输入法期间会话可能已被 discardTap 清理，发键前必须复核请求是否仍有效。
        guard request.isValid() else {
            machine.rollbackBegin(keyRemainsDown: false)
            return .rejected(.invalidated, restoreIME: false)
        }
        // 输入法准备可能已等待一段时间，发全局单击前重新检查前台进程。
        if cfg.mode == .tap, request.currentProcess() != request.context.processID {
            machine.rollbackBegin(keyRemainsDown: false)
            // 结束请求被拒绝时原单击会话仍保持打开，不能提前切走正在使用的输入法。
            let shouldRestoreIME = !request.isTapStop
            if shouldRestoreIME { restoreIME(cfg) }
            return .rejected(.foregroundMismatch, restoreIME: shouldRestoreIME)
        }
        switch emit(result.emission, cfg) {
        case .succeeded:
            return .emitted(result.emission)
        case .failedCleanly:
            machine.rollbackBegin(keyRemainsDown: false)
            let shouldRestoreIME = !request.isTapStop
            if shouldRestoreIME { restoreIME(cfg) }
            return .rejected(.emitFailed, restoreIME: shouldRestoreIME)
        case .failedWithKeyDown:
            machine.rollbackBegin(keyRemainsDown: true)
            let shouldRestoreIME = !request.isTapStop
            if shouldRestoreIME { restoreIME(cfg) }
            return .rejected(.emitFailedWithKeyDown, restoreIME: shouldRestoreIME)
        }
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

    /// IME 恢复任务的代际令牌：每次发出新会话的触发键前自增，作废前一会话在途的 4s 延迟恢复
    /// （否则旧恢复会在新会话中途切回旧输入法并清掉保存状态）。仅在 queue 上读写。
    private static var restoreGeneration = 0

    private static func scheduleIMERestore() {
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

    private static func restoreIMEIfNeeded(_ cfg: VoiceTriggerConfig) {
        guard cfg.imeBundlePrefix != nil else { return }
        scheduleIMERestore()
    }

    // MARK: - 按键合成

    private static func post(down: Bool, config: VoiceTriggerConfig) -> Bool {
        guard let (keycode, flag, deviceBit) = VoiceTriggerConfig.keyTable[config.keyName] else {
            FileHandle.standardError.write("未知触发键名: \(config.keyName)\n".data(using: .utf8)!)
            return false
        }
        let src = CGEventSource(stateID: .hidSystemState)
        guard let ev = CGEvent(keyboardEventSource: src, virtualKey: keycode, keyDown: down) else { return false }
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
        return true
    }

    @discardableResult
    private static func emit(_ emission: VoiceTriggerStateMachine.Emission,
                             config cfg: VoiceTriggerConfig) -> VoiceTriggerExecutor.EmitResult {
        VoiceTriggerExecutor.emit(emission, config: cfg, post: post)
    }

    // MARK: - 对外接口（异步，不阻塞 BLE queue）

    // hold 模式的抖动防护：
    // 遥控器语音键存在抖动（极短的 START/STOP 对），若如实转发会变成"Option 极短点按"，
    // 被豆包当成"单击=开始长录音"。两道防线：
    //  1) 松开去抖：收到 end 后等 250ms 再真正松键，期间来了新 begin 则合并（不重复按下）
    //  2) 最短按住：Option 至少按住 1000ms 再松，避免落入"单击"判定
    // tap：一次物理按下只在 begin 发键；end/shutdown 不再补发，否则「单击开、再击关」会在松开时被立刻关掉。
    // double：begin 发双击开始，end/shutdown 若当前双击会话活跃则补发一次单击结束（豆包默认设置）。
    private static var machine = VoiceTriggerStateMachine()
    private static var downAtNs: UInt64 = 0
    private static var releaseWork: DispatchWorkItem?
    private static let minHoldMs: UInt64 = 1000
    private static let releaseDebounceMs = 250

    /// 遥控器语音键按下
    static func begin(_ request: VoiceTriggerRequest,
                      completion: @escaping (VoiceTriggerBeginResult) -> Void = { _ in }) {
        queue.async {
            guard request.isValid() else {
                completion(.rejected)
                return
            }
            releaseWork?.cancel()
            releaseWork = nil
            let outcome = VoiceTriggerExecutor.runBegin(
                machine: &machine,
                request: request,
                bumpRestoreGeneration: { restoreGeneration &+= 1 },
                switchIME: switchIMEIfNeeded,
                restoreIME: restoreIMEIfNeeded,
                emit: emit
            )
            switch outcome {
            case .emitted(let emission):
                if emission == .keyDown {
                    downAtNs = DispatchTime.now().uptimeNanoseconds
                }
                completion(.emitted)
            case .rejected(.emitFailedWithKeyDown, _):
                completion(.failedWithKeyDown)
            case .skipped, .rejected:
                completion(.rejected)
            }
        }
    }

    /// 遥控器语音键松开
    static func end(keepTapOpen: Bool) {
        queue.async {
            if VoiceTriggerExecutor.runEnd(
                machine: &machine,
                keepTapOpen: keepTapOpen,
                emit: emit,
                restoreIME: restoreIMEIfNeeded,
                scheduleIMERestore: scheduleIMERestore
            ) == .scheduleHoldRelease {
                let heldMs = (DispatchTime.now().uptimeNanoseconds - downAtNs) / 1_000_000
                let extraForMinHold = heldMs >= minHoldMs ? 0 : Int(minHoldMs - heldMs)
                let wait = max(extraForMinHold, releaseDebounceMs)
                let work = DispatchWorkItem {
                    guard let action = machine.completeHoldRelease() else { return }
                    let result = emit(action.emission, config: action.config)
                    machine.finishReleaseEmission(action, result: result)
                    restoreIMEIfNeeded(action.config)
                }
                releaseWork = work
                queue.asyncAfter(deadline: .now() + .milliseconds(wait), execute: work)
            }
        }
    }

    /// 放弃 tap 会话（如结束键因前台变化被拒发）时，仅在无活跃/待释放会话时安排恢复输入法，不补发按键。
    static func scheduleRestoreIME(for config: VoiceTriggerConfig) {
        guard config.imeBundlePrefix != nil else { return }
        queue.async {
            guard machine.isIdle else { return }
            scheduleIMERestore()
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
    /// 仍按着的 hold 触发键或活跃的 double 会话，并取回待恢复输入法；tap 不补发单击。返回时全局键态已清理。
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

        if let action = machine.shutdown() {
            let result = emit(action.emission, config: action.config)
            machine.finishReleaseEmission(action, result: result)
        }
        let source = savedInputSource
        savedInputSource = nil
        return source
    }
}
