import Foundation
import os

/// 按键映射状态机（DESIGN.md §3.1-§3.3）。
///
/// 职责：把 `HIDEngine` 产出的原始 `ButtonEvent` 流，按每个物理键的触发模型
/// （tap / hold / double / gesture / layer）解析成 `Action`，交给 `ActionRunning` 执行。
/// 不碰硬件、不碰 UI，纯逻辑 + 定时器。
///
/// 触发模型（逐键、互相独立的小状态机）：
/// - tap：按下后在 holdMs 内松开 = 短按。若该键配了 `double` 且 `doubleMs>0`，松开后进入
///   `waitingDouble`，等满 doubleMs 窗口确认没有第二次按下才发 tap；否则（无 double 或
///   doubleMs==0）松开即零延迟发 tap。
/// - hold：按住超过 holdMs 未松开 = 长按（串行 queue 上 asyncAfter 定时）。触发后打
///   `holdFired` 标记，松开时不再补发 tap。
/// - 滚轮：长按槽是滚轮时，或长按槽为空且当前短按动作是滚轮时，长按会持续滚动。
///   重复回调沿用本次按压的 `seq`，松开或切换场景时作废。
/// - double：`doubleMs>0` 时，`waitingDouble` 期间的第二次按下即判定双击，立即发 `double`
///   动作并吞掉这次按下的 tap/hold。
/// - gesture（仅 ok 键）：ok 物理按住期间若有方向键按下，发 `ok.gesture[方向]`，
///   并同时抑制本次 ok 的 tap 和该方向键自身动作。即使已越过 hold 阈值仍可触发，
///   符合用户“先按住、再选方向”的自然操作节奏。
/// - layer：hold 动作为 `.layerMomentary(n)` 时，按住期间生效层 n，松开回落；`.layerToggle(n)`
///   点击锁定/解锁。生效层变化调 `delegate.layerChanged`。层激活时，其他键的短按优先查
///   `binding.layers["\(层)"]`，缺失再退回 `tap`。
///
/// 绑定解析：per-app overlay 按动作槽覆盖；同一键未声明的 tap/hold/double/手势/模式动作
/// 继续继承 global，避免 App Profile 覆盖短按后意外丢掉全局手势或功能模式。
///
/// 线程模型：对外方法（`setConfig`/`setActiveProfile`/`handle`）都把工作投递到同一条串行
/// queue，所有可变状态与定时器回调都只在该 queue 上读写。定时器不用 DispatchWorkItem 取消，
/// 而是每个键持一个自增 `seq` 令牌，回调进来先校验令牌是否仍是最新——按下/松开/被抢占都会
/// 递增令牌，从而作废在途的旧定时器（等价于取消，且对重入更稳）。
///
/// 并发标注：隔离由串行 queue 而非编译器保证，故 `@unchecked Sendable`（同 `ATVVBridge`）。
final class MappingEngine: @unchecked Sendable {

    // MARK: - 逐键状态

    private enum Phase {
        case idle           // 空闲
        case down           // 物理按下中，hold 定时器在途
        case waitingDouble  // 已松开一次，等 doubleMs 窗口确认是否双击
        case consumed       // 本次按压已决断（双击/被手势吞），等物理松开，松开时不产出
    }

    private struct KeyState {
        var phase: Phase = .idle
        var seq: Int = 0            // 定时器令牌：任何状态迁移都自增以作废在途回调
        var holdFired = false       // 本次按压的 hold 是否已触发
        var suppressTap = false     // 手势吞掉了本键（ok）的 tap，松开时不产出
        var scroll: ScrollPress?
    }

    private struct ScrollPress {
        let tap: MouseScroll?
        let hold: MouseScroll?
    }

    // MARK: - 依赖与配置

    private let runner: ActionRunning
    private let inputGate: KeyInputGate?
    private weak var delegate: MappingEngineDelegate?

    private var config: MappingConfig
    private var globalProfile: [String: KeyBinding]
    private var activeOverlay: [String: KeyBinding]?   // 当前前台 app 的覆盖层（nil=纯 global）
    private var activeBundleID: String?

    // MARK: - 运行时状态

    private var states: [RemoteKey: KeyState] = [:]

    /// 锁定层（layerToggle 设置，0=基础层）。
    private var lockedLayer = 0
    /// 瞬时层（layerMomentary 设置，按住期间覆盖 lockedLayer）。
    private var momentaryLayer: Int?
    /// 瞬时层的持有键，松开时清除。
    private var momentaryOwner: RemoteKey?
    /// 上次通知过的生效层，去重 layerChanged。
    private var lastNotifiedLayer = 0
    /// 锁定层长时无遥控操作自动回到基础层，防止用户忘记退出后按键语义一直改变。
    static let lockedLayerIdleMs = 20_000
    /// 自增令牌作废旧的空闲回调，与按键定时器使用同一模式。
    private var lockedLayerIdleSeq = 0

    /// 生效层 = 瞬时层优先，否则锁定层。
    private var effectiveLayer: Int { momentaryLayer ?? lockedLayer }

    /// 基础方向键路由所需的 OK 物理状态。
    private var okPhysicallyDown = false

    /// 浮层键捕获（M5 v2「UI 模态路由」）：非 nil 时按键事件不走动作分发，
    /// 经 mainDispatch 投递到主线程交给浮层处理；浮层关闭（置 nil）即恢复。
    typealias OverlayHandler = (ButtonEvent, @escaping @Sendable () -> Bool) -> Void
    private var overlayHandler: OverlayHandler?

    // MARK: - 全局逃生键（P2：模式迷路兜底）

    /// 长按菜单键 1.5s = 逃生：清所有层、退出 App 控制模式、关闭所有浮层，回基础层。
    /// 硬编码、独立于配置——迷路的用户不需要记得自己配过什么。
    private static let escapeHoldMs = 1500
    /// 逃生定时器令牌：菜单键任何按下/松开都自增，作废在途回调（同 KeyState.seq 机制）。
    private var escapeSeq = 0
    /// UI 侧接线钩子（主线程回调）：逃生触发时关闭所有浮层/HUD（OverlayCenter 全收）。
    /// 引擎自身已清捕获态与层，未接线（CLI 模式）也能自愈；接线期设置，之后只读。
    var onEscapeHatch: (() -> Void)?

    // MARK: - 暂停遥控（suspend）

    /// 暂停位（跨线程只读查询用锁；变更在引擎执行上下文内完成）。
    private let suspendedLock = OSAllocatedUnfairLock(initialState: false)
    /// 只读：遥控是否处于暂停态（UI toggle 显示用，任意线程可读）。
    var isSuspended: Bool { suspendedLock.withLock { $0 } }
    /// 暂停态变化钩子（引擎执行上下文回调；AppServices 接线：
    /// true → 卸载设备限定映射，让遥控器恢复系统默认按键行为，
    /// false → 重装映射。接线期设置，之后只读。
    var onSuspendChanged: ((Bool) -> Void)?

    /// 暂停/恢复遥控。暂停期间所有按键事件（含 IOHID 通道的返回键）在引擎入口丢弃，
    /// 并复位输入运行态（清层/在途定时器，防卡键卡层）；重复设置同值为幂等无副作用。
    func setSuspended(_ suspended: Bool) {
        dispatch { [weak self] in
            guard let self else { return }
            let changed = self.suspendedLock.withLock { current -> Bool in
                guard current != suspended else { return false }
                current = suspended
                return true
            }
            guard changed else { return }
            // 暂停即回到干净基态：锁定层一并清除（_resetInputState 只清瞬时层），
            // 恢复后从基础层开始，不残留看不见的模式态；鼠标模式一并退出。
            if suspended {
                self.lockedLayer = 0
                self.invalidateLockedLayerIdleTimer()
                MouseMode.shared.deactivate()
            }
            self._resetInputState(suspended ? "遥控暂停" : "遥控恢复")
            self.onSuspendChanged?(suspended)
        }
    }

    // MARK: - 基础方向键连发

    static let repeatDelayMs = 350
    static let repeatIntervalMs = 65
    static let maxRepeatsPerPress = 50
    private static let repeatLimitSeconds = 4

    private var inputToken: UInt64?
    private var arrowSequence: UInt64 = 0
    private var baseArrowPresses: [RemoteKey: UInt64] = [:]
    private var repeatingArrows: Set<RemoteKey> = []

    private var canRepeatBaseArrows: Bool {
        effectiveLayer == 0 && !okPhysicallyDown && overlayHandler == nil
            && !MouseMode.shared.isActive && !TransientSystemUI.isMissionControlActive()
    }

    private func handleBaseArrow(_ key: RemoteKey, name: String) {
        guard baseArrowPresses[key] == nil else { return }
        arrowSequence &+= 1
        baseArrowPresses[key] = arrowSequence
        repeatingArrows.insert(key)
        runner.runBaseArrow(name, repeating: false)
        let deadline = now() + .seconds(Self.repeatLimitSeconds)
        scheduleArrow(key, name: name, press: arrowSequence,
                      delay: Self.repeatDelayMs, remaining: Self.maxRepeatsPerPress, deadline: deadline)
    }

    private func scheduleArrow(_ key: RemoteKey, name: String, press: UInt64, delay: Int, remaining: Int,
                               deadline: DispatchTime) {
        scheduleInput(delay) { [weak self] in
            guard let self, self.baseArrowPresses[key] == press, self.repeatingArrows.contains(key),
                  self.canRepeatBaseArrows, !self.isSuspended, self.now() < deadline else { return }
            self.runner.runBaseArrow(name, repeating: true)
            if remaining > 1 {
                self.scheduleArrow(key, name: name, press: press,
                                   delay: Self.repeatIntervalMs, remaining: remaining - 1, deadline: deadline)
            }
        }
    }

    private static let nativeArrowName: [RemoteKey: String] = [
        .up: "up_arrow", .down: "down_arrow", .left: "left_arrow", .right: "right_arrow",
    ]

    // MARK: - 定时/调度注入（便于 selfCheck 用虚拟时钟做确定性测试）

    /// 把工作投递到执行上下文（生产=串行 queue.async；测试=同步就地执行）。
    private let dispatch: (@escaping () -> Void) -> Void
    /// 延迟 ms 毫秒后在执行上下文回调（生产=queue.asyncAfter；测试=虚拟时钟登记）。
    private let scheduleAfter: (Int, @escaping () -> Void) -> Void
    private let now: () -> DispatchTime
    /// 浮层回调投递到主线程（生产=DispatchQueue.main.async；测试=同步就地执行）。
    private let mainDispatch: (@escaping () -> Void) -> Void

    // MARK: - 初始化

    /// 契约要求的入口初始化：内部自建串行 queue，定时器同落该 queue。
    convenience init(config: MappingConfig, runner: ActionRunning, delegate: MappingEngineDelegate?,
                     inputGate: KeyInputGate? = nil) {
        let queue = DispatchQueue(label: "com.miremote.mapping", qos: .userInitiated)
        self.init(config: config,
                  runner: runner,
                  delegate: delegate,
                  dispatch: { work in queue.async(execute: work) },
                  scheduleAfter: { ms, work in
                      queue.asyncAfter(deadline: .now() + .milliseconds(max(0, ms)), execute: work)
                  },
                  mainDispatch: { work in DispatchQueue.main.async(execute: work) },
                  inputGate: inputGate)
    }

    /// 指定初始化：注入调度闭包，供 selfCheck 用同步/虚拟时钟驱动。
    private init(config: MappingConfig,
                 runner: ActionRunning,
                 delegate: MappingEngineDelegate?,
                 dispatch: @escaping (@escaping () -> Void) -> Void,
                 scheduleAfter: @escaping (Int, @escaping () -> Void) -> Void,
                 mainDispatch: @escaping (@escaping () -> Void) -> Void = { $0() },
                 inputGate: KeyInputGate? = nil,
                 now: @escaping () -> DispatchTime = DispatchTime.now) {
        self.config = config
        self.runner = runner
        self.inputGate = inputGate
        self.delegate = delegate
        self.dispatch = dispatch
        self.scheduleAfter = scheduleAfter
        self.mainDispatch = mainDispatch
        self.now = now
        self.globalProfile = config.profiles["global"] ?? [:]
    }

    // MARK: - 对外 API（均切到执行上下文）

    /// 热加载配置。重算 global 与当前 overlay，作废滚轮按压。
    func setConfig(_ config: MappingConfig) {
        dispatch { [weak self] in self?._setConfig(config) }
    }

    /// 前台 app 变化时调用。解析该 bundle 的 overlay，找不到则纯用 global。
    func setActiveProfile(_ bundleID: String?) {
        dispatch { [weak self] in self?._setActiveProfile(bundleID) }
    }

    /// 喂入原始按键事件。核心入口。
    func handle(_ event: ButtonEvent) {
        let token = inputGate?.token
        dispatch { [weak self] in
            guard let self else { return }
            self.withInput(token) { self._handle(event) }
        }
    }

    /// Drop a stale press without running its release/tap binding.
    func cancelDirectionPress(_ key: RemoteKey, token: UInt64?) {
        dispatch { [weak self] in
            guard let self else { return }
            self.withInput(token) {
                self.baseArrowPresses.removeValue(forKey: key)
                self.repeatingArrows.remove(key)
                if let old = self.states[key] {
                    self.states[key] = KeyState(seq: old.seq &+ 1)
                }
                if self.momentaryOwner == key { self.clearMomentary() }
                _ = MouseMode.shared.handle(key: key, isDown: false)
            }
        }
    }

    private func withInput(_ token: UInt64?, _ work: () -> Void) {
        if let inputGate {
            guard let token, inputGate.allows(token) else { return }
        }
        inputToken = token
        defer { inputToken = nil }
        work()
    }

    private func scheduleInput(_ delay: Int, _ work: @escaping () -> Void) {
        let token = inputToken
        scheduleAfter(delay) { [weak self] in self?.withInput(token, work) }
    }

    /// 复位输入运行态：作废在途定时器，清按键相位、瞬时层和 OK 物理状态。
    /// 设备移除、系统睡眠、权限失效等可能丢 keyUp 的场景调用，防止卡键/卡层。
    func resetInputState(reason: String) {
        dispatch { [weak self] in self?._resetInputState(reason) }
    }

    /// Workspace 场景变化或服务退出时结束滚轮按压。
    func cancelMouseScroll() {
        dispatch { [weak self] in self?.cancelScrollPresses() }
    }

    /// M5 v2 浮层键捕获：handler 非 nil 时所有遥控键改喂浮层（主线程回调），
    /// 置 nil 恢复正常动作分发。切换时复位输入运行态（清在途定时器/相位，防卡键）。
    func setOverlayCapture(_ handler: OverlayHandler?) {
        dispatch { [weak self] in
            guard let self else { return }
            self.overlayHandler = handler
            self._resetInputState(handler != nil ? "浮层打开" : "浮层关闭", preserveEscapePress: true)
        }
    }

    // MARK: - 对外 API 实现（均在执行上下文内）

    private func _setConfig(_ config: MappingConfig) {
        cancelScrollPresses()
        self.config = config
        self.globalProfile = config.profiles["global"] ?? [:]
        // overlay 随新配置重解析（同一 bundle 的绑定可能已改）。
        if let b = activeBundleID, let p = config.profiles[b] {
            activeOverlay = p
        } else {
            activeOverlay = nil
        }

        log("CONFIG reloaded holdMs=\(config.settings.holdMs) doubleMs=\(config.settings.doubleMs)")
    }

    private func _setActiveProfile(_ bundleID: String?) {
        cancelScrollPresses()
        activeBundleID = bundleID
        if let b = bundleID, let p = config.profiles[b] {
            activeOverlay = p
            log("PROFILE overlay=\(b)")
        } else {
            activeOverlay = nil
            log("PROFILE global (bundle=\(bundleID ?? "nil"))")
        }
    }

    private func _resetInputState(_ reason: String, preserveEscapePress: Bool = false) {
        // 保留 states 条目、只 bump seq：直接清空会让新按压的 seq 从 0 重计，
        // 可能与在途旧定时器的令牌撞值而误触发。
        for (key, st) in states {
            states[key] = KeyState(seq: st.seq &+ 1)
        }
        baseArrowPresses.removeAll()
        repeatingArrows.removeAll()
        if !preserveEscapePress { escapeSeq &+= 1 }
        okPhysicallyDown = false
        momentaryLayer = nil
        momentaryOwner = nil
        recomputeLayer()

        log("RESET input state (\(reason))")
    }

    private func cancelScrollPresses() {
        for (key, st) in states where st.scroll != nil {
            states[key] = KeyState(seq: st.seq &+ 1)
        }
    }

    private func _handle(_ event: ButtonEvent) {
        // 暂停态：遥控完全惰性——不进状态机、不追踪逃生、不喂浮层。
        if suspendedLock.withLock({ $0 }) { return }
        if baseArrowPresses[event.key] != nil {
            if !event.isDown {
                baseArrowPresses.removeValue(forKey: event.key)
                repeatingArrows.remove(event.key)
            }
            return
        }
        // 锁定控制模式中的每次遥控操作都延后空闲退出。
        if lockedLayer != 0 { restartLockedLayerIdleTimer() }
        // 全局逃生键跟踪必须在浮层捕获分支【之前】：浮层打开时事件不进状态机，
        // 但长按菜单 1.5s 的逃生兜底在任何状态（含捕获态）都要生效。
        if event.key == .menu {
            escapeSeq &+= 1
            if event.isDown {
                let token = escapeSeq
                scheduleInput(Self.escapeHoldMs) { [weak self] in self?.onEscapeTimer(token) }
            }
        }
        // 浮层捕获态：事件不进状态机，直接转交浮层（主线程）。
        if let overlayHandler {
            let isCurrent: @Sendable () -> Bool = { [gate = inputGate, token = inputToken] in
                guard let gate else { return true }
                guard let token else { return false }
                return gate.allows(token)
            }
            mainDispatch {
                if isCurrent() { overlayHandler(event, isCurrent) }
            }
            return
        }
        // 鼠标模式：方向/OK/菜单/返回由 MouseMode 消费（方向=移动、OK=左键、菜单=右键、
        // 返回=退出模式），消费后不再走普通映射；其余键（电源/音量/语音）照常。
        if MouseMode.shared.handle(key: event.key, isDown: event.isDown) {
            if states[event.key]?.scroll != nil || (event.key == .back && event.isDown) {
                cancelScrollPresses()
            }
            return
        }
        // Home 打开的调度中心模式：左右直接切 Space，并续期 20 秒状态窗口。
        // 同一次按压的 keyUp 也在此吞掉，避免给普通按键状态机留下孤儿事件。
        if TransientSystemUI.isMissionControlActive(), event.key.isDirection {
            if states[event.key]?.scroll != nil { cancelScrollPresses() }
            if event.isDown {
                switch event.key {
                case .left:  runner.run(.system("space_left"))
                case .right: runner.run(.system("space_right"))
                case .up:    runner.run(.keyStroke(key: "up_arrow", mods: []))
                case .down:  runner.run(.keyStroke(key: "down_arrow", mods: []))
                default: break
                }
                TransientSystemUI.markMissionControlEntered()
                log("MISSION CONTROL \(event.key)")
            }
            return
        }
        if event.key == .ok {
            okPhysicallyDown = event.isDown
            if event.isDown { repeatingArrows.removeAll() }
        }
        if event.isDown, let arrow = Self.nativeArrowName[event.key], canRepeatBaseArrows {
            handleBaseArrow(event.key, name: arrow)
            return
        }
        if event.isDown {
            handleDown(event.key)
        } else {
            handleUp(event.key)
        }
    }

    // MARK: - 按下

    private func handleDown(_ key: RemoteKey) {
        var st = states[key] ?? KeyState()
        if st.phase == .down, st.scroll != nil { return }

        // 1) 手势：OK 整个物理按住期间都有效。不能把判定窗口卡在 holdMs 内，
        //    否则用户自然地“按稳 OK 再按方向”时，手势会被长按抢走。
        if key.isDirection, let dir = gestureDirection(key) {
            let okState = states[.ok] ?? KeyState()
            // 禁用和旧配置中的不支持动作走普通按键路径。
            if okState.phase == .down,
               let gestureAction = binding(for: .ok)?.gesture?[dir], gestureAction.canRunAsOKGesture {
                // 抑制 ok：作废其 hold 定时器 + 标记松开不产出 tap。
                var ok = okState
                ok.seq &+= 1
                ok.suppressTap = true
                states[.ok] = ok
                // 抑制方向键自身：进 consumed，松开时不产出。
                st.phase = .consumed
                st.seq &+= 1
                states[key] = st
                perform(gestureAction, key: .ok, isHold: false)
                log("GESTURE ok+\(dir)")
                return
            }
        }

        // 2) 双击窗口内的第二次按下 → 判定双击。
        if st.phase == .waitingDouble {
            st.seq &+= 1                 // 作废在途的 double→tap 定时器
            st.phase = .consumed         // 吞掉这次按压的松开
            st.scroll = nil
            states[key] = st
            perform(doubleAction(for: key), key: key, isHold: false)
            log("DOUBLE \(key)")
            return
        }

        // 3) 常规按下：进 down，起 hold 定时器。
        st.phase = .down
        st.holdFired = false
        st.suppressTap = false
        st.scroll = scrollPress(for: key)
        st.seq &+= 1
        let token = st.seq
        states[key] = st

        scheduleInput(config.settings.holdMs) { [weak self] in
            self?.onHoldTimer(key, token)
        }
    }

    private func onEscapeTimer(_ token: Int) {
        guard escapeSeq == token else { return }   // 菜单键已松开/重按，逃生作废
        fireEscapeHatch()
    }

    /// 逃生动作本体：清捕获态 → 清锁定/瞬时层 → 消费掉菜单键本次按压（松开不再产出）
    /// → 强制通知 layerChanged(0)（层本就是 0 时 recomputeLayer 去重不发，这里补发，
    /// UI 依此关 HUD/角标）→ 主线程通知 UI 侧关闭所有浮层。
    private func fireEscapeHatch() {
        cancelScrollPresses()
        overlayHandler = nil
        MouseMode.shared.deactivate()   // 迷路兜底：鼠标模式一并退出
        lockedLayer = 0
        invalidateLockedLayerIdleTimer()
        momentaryLayer = nil
        momentaryOwner = nil
        if var st = states[.menu] {
            st.seq &+= 1
            st.phase = .consumed
            st.holdFired = false
            st.suppressTap = false
            states[.menu] = st
        }
        let notified = lastNotifiedLayer
        recomputeLayer()
        if notified == 0 { delegate?.layerChanged(0) }

        log("ESCAPE 长按菜单 \(Self.escapeHoldMs)ms → 回全局层/关浮层")
        // Once escape has fired, finish closing the UI even if the input session ends.
        if let hook = onEscapeHatch { mainDispatch(hook) }
    }

    private func onHoldTimer(_ key: RemoteKey, _ token: Int) {
        guard var st = states[key], st.seq == token, st.phase == .down, !st.holdFired else { return }
        st.holdFired = true
        let scroll = st.scroll?.hold
        // 非滚轮长按仍须处理松手（例如瞬时层的持有键），此刻已不会再触发短按滚轮。
        if scroll == nil { st.scroll = nil }
        states[key] = st
        // 基础文字输入态保护删除键：Profile 的 hold 不能篡改它。用户明确打开开关时，
        // 长按执行“全选 + 删除”；默认关闭时仍只发送普通 Delete。
        if key == .back, effectiveLayer == 0 {
            if config.settings.deleteAllOnHold == true {
                runner.run(.macro(steps: [
                    .action(.keyStroke(key: "a", mods: ["left_cmd"])),
                    .action(.keyStroke(key: "delete", mods: [])),
                ]))
            } else {
                // 返回键的原始 HID usage 无法经 hidutil 直通；默认长按至少保持普通 Delete，
                // 绝不执行 Profile 的自定义 hold。
                runner.run(.keyStroke(key: "delete", mods: []))
            }
        } else if let scroll {
            repeatScroll(scroll, key: key, token: token)
        } else {
            perform(binding(for: key)?.hold, key: key, isHold: true)
        }
        log("HOLD \(key)")
    }

    private func repeatScroll(_ scroll: MouseScroll, key: RemoteKey, token: Int) {
        guard let st = states[key], st.seq == token, st.phase == .down else { return }
        runner.run(.mouseScroll(scroll))
        scheduleInput(scroll.repeatMs) { [weak self] in
            self?.repeatScroll(scroll, key: key, token: token)
        }
    }

    // MARK: - 松开

    private func handleUp(_ key: RemoteKey) {
        guard var st = states[key] else { return }

        switch st.phase {
        case .idle:
            return

        case .waitingDouble:
            // 双击窗口里不应出现同键松开（应在按下时已消费）；忽略，保持等待。
            return

        case .consumed:
            // 双击第二次按压 / 被手势吞：松开只复位。
            states[key] = KeyState(seq: st.seq &+ 1)

        case .down:
            st.seq &+= 1   // 作废在途 hold 定时器

            if st.holdFired || st.suppressTap {
                if momentaryOwner == key { clearMomentary() }
                states[key] = KeyState(seq: st.seq)
            } else {
                // 短按候选。配了 double 且 doubleMs>0 → 进等待窗口；否则零延迟发 tap。
                let hasDouble = doubleAction(for: key) != nil
                if hasDouble, config.settings.doubleMs > 0 {
                    st.phase = .waitingDouble
                    let token = st.seq
                    states[key] = st
                    scheduleInput(config.settings.doubleMs) { [weak self] in
                        self?.onDoubleTimer(key, token)
                    }
                } else {
                    states[key] = KeyState(seq: st.seq)
                    fireTap(key, scroll: st.scroll?.tap)
                    log("TAP \(key)")
                }
            }
        }
    }

    private func onDoubleTimer(_ key: RemoteKey, _ token: Int) {
        guard let st = states[key], st.seq == token, st.phase == .waitingDouble else { return }
        states[key] = KeyState(seq: st.seq)
        fireTap(key, scroll: st.scroll?.tap)
        log("TAP(after double window) \(key)")
    }

    // MARK: - 动作分发

    private func fireTap(_ key: RemoteKey, scroll: MouseScroll?) {
        // 从 MiRemote 打开 Mission Control 后，Home/菜单的首要语义是退出该系统态。
        // 发 Esc 比再次 open Mission Control.app 可靠，并且只消费一次。
        if effectiveLayer == 0, (key == .menu || key == .home),
           TransientSystemUI.consumeMissionControlExit() {
            runner.run(.keyStroke(key: "escape", mods: []))
            log("\(key) 退出 Mission Control")
            return
        }
        let action = tapAction(for: key, binding: binding(for: key))
        if case .mouseScroll = action {
            if let scroll { runner.run(.mouseScroll(scroll)) }
        } else {
            perform(action, key: key, isHold: false)
        }
    }

    /// 短按分发：层激活时优先 `layers["\(层)"]`，缺失退回 `tap`。
    private func tapAction(for key: RemoteKey, binding: KeyBinding?) -> Action? {
        let layer = effectiveLayer
        if layer != 0, let layered = binding?.layers?["\(layer)"] {
            return layered
        } else if layer == 0, key == .ok {
            // 基础状态默认是系统确认/换行；仅 per-app profile 的显式覆盖可改写
            //（如飞书设了「Cmd+Enter 发送」）。global 改不动——见 overlayDeclared。
            return overlayDeclared(.ok)?.tap ?? .keyStroke(key: "return", mods: [])
        } else if layer == 0, key == .back {
            // 无论是否启用长按删除全部，短按都必须是普通 Delete。
            return .keyStroke(key: "delete", mods: [])
        } else if layer == 0, let arrow = Self.nativeArrowName[key] {
            // OK 手势未命中等回退路径仍保持光标语义。
            return .keyStroke(key: arrow, mods: [])
        }
        return binding?.tap
    }

    private func scrollPress(for key: RemoteKey) -> ScrollPress? {
        if key == .back, effectiveLayer == 0 { return nil }
        let binding = binding(for: key)
        let tap: MouseScroll?
        if case .mouseScroll(let scroll) = tapAction(for: key, binding: binding) {
            tap = scroll
        } else {
            tap = nil
        }
        let hold: MouseScroll?
        switch binding?.hold {
        case .mouseScroll(let scroll): hold = scroll
        case nil: hold = tap
        default: hold = nil
        }
        guard tap != nil || hold != nil else { return nil }
        return ScrollPress(tap: tap, hold: hold)
    }

    /// 统一动作执行：层动作由引擎内部消化，其余交给 runner。
    private func perform(_ action: Action?, key: RemoteKey, isHold: Bool) {
        guard let action else { return }
        switch action {
        case .layerMomentary(let n):
            if isHold {
                activateMomentary(n, owner: key)
            } else {
                // 瞬时层依赖“按住/松开”语义，短按位无从回落——忽略并记录。
                log("layer_momentary on tap ignored for \(key)")
            }
        case .layerToggle(let n):
            toggleLayer(n)
        case .mouseScroll where isHold:
            // 只有按下时捕获的长按滚轮绑定可以开始重复。
            break
        case .mouseMode, .system("mission_control"):
            cancelScrollPresses()
            runner.run(action)
        default:
            runner.run(action)
        }
    }

    // MARK: - 层管理

    private func toggleLayer(_ n: Int) {
        lockedLayer = (lockedLayer == n) ? 0 : n
        if lockedLayer == 0 {
            invalidateLockedLayerIdleTimer()
        } else {
            restartLockedLayerIdleTimer()
        }
        recomputeLayer()
    }

    private func restartLockedLayerIdleTimer() {
        lockedLayerIdleSeq &+= 1
        let token = lockedLayerIdleSeq
        scheduleAfter(Self.lockedLayerIdleMs) { [weak self] in
            guard let self, self.lockedLayerIdleSeq == token, self.lockedLayer != 0 else { return }
            if self.states.values.contains(where: {
                $0.phase == .down && $0.holdFired && !$0.suppressTap && $0.scroll?.hold != nil
            }) {
                self.restartLockedLayerIdleTimer()
                return
            }
            self.lockedLayer = 0
            self.lockedLayerIdleSeq &+= 1
            self.recomputeLayer()
            log("锁定控制模式空闲 \(Self.lockedLayerIdleMs / 1000)s → 自动回到基础层")
        }
    }

    private func invalidateLockedLayerIdleTimer() {
        lockedLayerIdleSeq &+= 1
    }

    private func activateMomentary(_ n: Int, owner: RemoteKey) {
        momentaryLayer = n
        momentaryOwner = owner
        recomputeLayer()
    }

    private func clearMomentary() {
        momentaryLayer = nil
        momentaryOwner = nil
        recomputeLayer()
    }

    private func recomputeLayer() {
        let eff = effectiveLayer
        guard eff != lastNotifiedLayer else { return }
        repeatingArrows.removeAll()
        cancelScrollPresses()
        lastNotifiedLayer = eff

        delegate?.layerChanged(eff)
        log("LAYER \(eff)")
    }

    // MARK: - 绑定解析与工具

    /// per-app overlay 对某键的【显式】声明（继承自 global 的值不算）。
    ///
    /// 基础文字输入态里只有 **OK 的短按** 认这种覆盖：OK 的语义恒为「确认/发送」，
    /// per-app 换个发送键（如飞书的 ⌘+Enter）不改变这颗键的心智模型；而 global 改不动，
    /// 一次误设不会污染所有 App。此前连 per-app 的显式设置也整条忽略——GUI 允许设、
    /// config.json 存得下、引擎运行时丢弃，用户只看到「设了没用」。
    ///
    /// 方向键与返回键**不**走这条放行：它们在基础态必须保持光标/删除语义，
    /// 而内置预设（Ghostty/浏览器/微信…）的 base 槽里躺着 back=Esc、左右=切标签一类
    /// 的历史绑定，一旦放行会让文字输入态突然删不了字、移不了光标。
    /// 这些 App 专属动作的正确归属是控制模式（layers["2"]）。
    private func overlayDeclared(_ key: RemoteKey) -> KeyBinding? {
        activeOverlay?[key.rawValue]
    }

    /// per-app overlay 只覆盖声明的键，其余继承 global。
    private func binding(for key: RemoteKey) -> KeyBinding? {
        let name = key.rawValue
        guard let overlay = activeOverlay?[name] else { return globalProfile[name] }
        guard var merged = globalProfile[name] else { return overlay }
        if let value = overlay.tap { merged.tap = value }
        if let value = overlay.hold { merged.hold = value }
        if let value = overlay.double { merged.double = value }
        if let values = overlay.gesture {
            var gestures = merged.gesture ?? [:]
            for (direction, action) in values { gestures[direction] = action }
            merged.gesture = gestures
        }
        if let values = overlay.layers {
            var layers = merged.layers ?? [:]
            for (mode, action) in values { layers[mode] = action }
            merged.layers = layers
        }
        return merged
    }

    /// 基础文字输入态不允许 Profile 通过 double 槽绕过方向/确认/删除保护。
    /// OK 的 layerToggle 仍是明确进入第二功能的入口，因此保留。
    /// 注意 OK 的 double 不随 tap 一起放开：给 OK 配双击会让「发送」这颗高频键
    /// 吃满 doubleMs 判定延迟，违反 DESIGN §3.1b「不靠双击做高频操作」。
    private func doubleAction(for key: RemoteKey) -> Action? {
        let action = binding(for: key)?.double
        guard effectiveLayer == 0 else { return action }
        switch key {
        case .up, .down, .left, .right, .back:
            return nil
        case .ok:
            if case .layerToggle = action { return action }
            return nil
        default:
            return action
        }
    }

    /// 方向键 → gesture 字典键名；非方向键返回 nil。
    private func gestureDirection(_ k: RemoteKey) -> String? {
        switch k {
        case .up:    return "up"
        case .down:  return "down"
        case .left:  return "left"
        case .right: return "right"
        default:     return nil
        }
    }

    private func log(_ msg: String) {
        delegate?.mappingLog("MAP \(msg)")
    }
}

// MARK: - 纯逻辑自测

extension MappingEngine {

    /// 记录 runner 收到的动作，供断言。
    private final class RecordingRunner: ActionRunning {
        var actions: [Action] = []
        var arrowRepeats: [Bool] = []
        func run(_ action: Action) { actions.append(action) }
        func runBaseArrow(_ name: String, repeating: Bool) {
            arrowRepeats.append(repeating)
            run(.keyStroke(key: name, mods: []))
        }
    }

    /// 记录层变化，供断言。
    private final class RecordingDelegate: MappingEngineDelegate {
        var layers: [Int] = []
        func mappingLog(_ message: String) {}
        func layerChanged(_ layer: Int) { layers.append(layer) }
    }

    /// 虚拟时钟：登记延迟回调，`advance` 按时间序触发（允许回调再登记新回调）。
    private final class ManualClock {
        private var now = 0
        var time: DispatchTime { DispatchTime(uptimeNanoseconds: UInt64(now) * 1_000_000) }
        private var pending: [(at: Int, work: () -> Void)] = []

        func schedule(_ ms: Int, _ work: @escaping () -> Void) {
            pending.append((now + max(0, ms), work))
        }

        func advance(_ ms: Int) {
            let target = now + ms
            while let idx = pending.enumerated()
                .filter({ $0.element.at <= target })
                .min(by: { $0.element.at < $1.element.at })?.offset {
                let item = pending.remove(at: idx)
                now = item.at
                item.work()
            }
            now = target
        }
    }

    /// 构造带 global profile 的测试配置。holdMs=100，doubleMs=80。
    private static func makeTestConfig() -> MappingConfig {
        var cfg = MappingConfig()
        cfg.settings.holdMs = 100
        cfg.settings.doubleMs = 80
        cfg.profiles["global"] = [
            // 只有 tap、无 double → 松开零延迟发 tap
            "back": KeyBinding(tap: .keyStroke(key: "escape", mods: [])),
            // 有 double，且层1有短按覆盖
            "up": KeyBinding(tap: .keyStroke(key: "up_arrow", mods: []),
                             double: .keyStroke(key: "page_up", mods: []),
                             layers: ["1": .keyStroke(key: "k", mods: ["right_option"])]),
            "down": KeyBinding(tap: .keyStroke(key: "down_arrow", mods: []),
                               layers: ["1": .keyStroke(key: "k", mods: ["right_option"])]),
            // hold=瞬时层1，gesture 上/右
            "ok": KeyBinding(tap: .keyStroke(key: "return", mods: []),
                             hold: .layerMomentary(1),
                             gesture: ["up": .system("mission_control"),
                                       "right": .keyStroke(key: "right_arrow", mods: [])]),
            // hold=锁定层2
            "tv": KeyBinding(tap: .system("volume_up"),
                             hold: .layerToggle(2)),
        ]
        return cfg
    }

    static func mouseScrollSelfCheck() -> Bool {
        var ok = true
        func expect(_ condition: Bool, _ message: String) {
            if !condition { ok = false; print("[MappingEngine.mouseScrollSelfCheck] FAIL: \(message)") }
        }

        let scrollUp = Action.mouseScroll(MouseScroll(direction: .up, pixelsPerTick: 24, repeatMs: 20))
        let scrollDown = Action.mouseScroll(MouseScroll(direction: .down, pixelsPerTick: 12, repeatMs: 30))
        var config = makeTestConfig()
        config.profiles["global"]?["volUp"] = KeyBinding(tap: scrollUp, layers: ["2": .system("volume_up")])
        config.profiles["global"]?["volDown"] = KeyBinding(tap: scrollDown)
        config.profiles["global"]?["tv"] = KeyBinding(tap: .layerToggle(2))

        func makeEngine(_ config: MappingConfig, gate: KeyInputGate? = nil)
            -> (MappingEngine, RecordingRunner, ManualClock) {
            let clock = ManualClock()
            let runner = RecordingRunner()
            let engine = MappingEngine(config: config, runner: runner, delegate: nil,
                                       dispatch: { $0() }, scheduleAfter: clock.schedule,
                                       inputGate: gate)
            return (engine, runner, clock)
        }

        func button(_ engine: MappingEngine, _ key: RemoteKey, down: Bool) {
            engine.handle(ButtonEvent(key: key, isDown: down, timeNs: 0))
        }

        do {
            let (engine, runner, clock) = makeEngine(config)
            for key in [RemoteKey.volUp, .volDown] {
                button(engine, key, down: true)
                clock.advance(10)
                button(engine, key, down: false)
            }
            clock.advance(500)
            expect(runner.actions == [scrollUp, scrollDown], "音量 ± 短按各发一个对应方向的事件")
        }

        for (key, action, interval) in [(RemoteKey.volUp, scrollUp, 20), (.volDown, scrollDown, 30)] {
            let (engine, runner, clock) = makeEngine(config)
            button(engine, key, down: true)
            clock.advance(99)
            button(engine, key, down: true)
            expect(runner.actions.isEmpty, "长按阈值前等待")
            clock.advance(1)
            expect(runner.actions == [action], "重复 down 不推迟首次滚动")
            button(engine, key, down: true)
            clock.advance(interval - 1)
            expect(runner.actions == [action], "按配置间隔重复")
            clock.advance(1 + interval)
            expect(runner.actions == [action, action, action], "每个间隔只发一个事件")
            button(engine, key, down: false)
            expect(runner.actions.count == 3, "松开不补发短按")
            button(engine, key, down: true)
            clock.advance(100)
            expect(runner.actions == Array(repeating: action, count: 4), "重新按下时旧重复回调作废")
            button(engine, key, down: false)
            clock.advance(500)
            expect(runner.actions.count == 4, "松开后无滚动")
        }

        do {
            var granted = true
            let gate = KeyInputGate { granted }
            let (engine, runner, clock) = makeEngine(config, gate: gate)
            expect(gate.open(), "滚轮权限已授权")
            button(engine, .volUp, down: true)
            clock.advance(100)
            expect(runner.actions == [scrollUp], "授权期间开始长按滚动")
            granted = false
            clock.advance(20)
            expect(gate.token == nil && runner.actions == [scrollUp], "权限失效时立即停止滚动")
            granted = true
            expect(gate.open(), "授权恢复后打开新的按键会话")
            clock.advance(500)
            expect(runner.actions == [scrollUp], "旧的滚动任务在新会话中保持失效")
        }

        let interruptions: [(String, (MappingEngine) -> Void)] = [
            ("设备移除", { $0.resetInputState(reason: "设备移除") }),
            ("系统睡眠", { $0.resetInputState(reason: "系统睡眠") }),
            ("桌面切换/服务退出", { $0.cancelMouseScroll() }),
            ("前台应用切换", { $0.setActiveProfile("test.other-app") }),
            ("配置热加载", { $0.setConfig(config) }),
            ("暂停遥控", { $0.setSuspended(true) }),
            ("浮层捕获", { $0.setOverlayCapture { _, _ in } }),
            ("切换功能模式", { engine in
                button(engine, .tv, down: true)
                button(engine, .tv, down: false)
            }),
        ]
        for (name, interrupt) in interruptions {
            for heldMs in [40, 120] {
                let (engine, runner, clock) = makeEngine(config)
                button(engine, .volUp, down: true)
                clock.advance(heldMs)
                let before = runner.actions
                expect(before.count == (heldMs == 40 ? 0 : 2), "\(name)：中断前状态正确")
                interrupt(engine)
                clock.advance(500)
                button(engine, .volUp, down: false)
                expect(runner.actions == before, "\(name)：作废持续滚动、待触发长按和旧松开")
            }
        }

        do {
            var config = config
            let volumeDown = Action.system("volume_down")
            config.profiles["global"]?["volUp"]?.hold = volumeDown
            config.profiles["global"]?["volDown"] = KeyBinding(tap: volumeDown, hold: scrollDown)
            let (engine, runner, clock) = makeEngine(config)
            button(engine, .volUp, down: true)
            clock.advance(200)
            button(engine, .volUp, down: false)
            expect(runner.actions == [volumeDown], "显式长按保留原非滚轮动作")
            button(engine, .volDown, down: true)
            clock.advance(130)
            button(engine, .volDown, down: false)
            expect(runner.actions == [volumeDown, scrollDown, scrollDown], "显式长按滚轮也会重复")
            button(engine, .tv, down: true)
            button(engine, .tv, down: false)
            button(engine, .volUp, down: true)
            button(engine, .volUp, down: false)
            expect(runner.actions.last == .system("volume_up"), "功能模式的音量键短按覆盖仍生效")
        }

        do {
            var config = config
            config.profiles["global"]?["volUp"]?.hold = .layerMomentary(1)
            let (engine, runner, clock) = makeEngine(config)
            button(engine, .volUp, down: true)
            clock.advance(100)
            expect(engine.effectiveLayer == 1, "配置了短按滚轮仍可长按进入瞬时层")
            button(engine, .volUp, down: false)
            expect(engine.effectiveLayer == 0 && runner.actions.isEmpty, "松手退出瞬时层且不补发滚轮")
        }

        do {
            var config = config
            config.profiles["global"]?["volUp"]?.double = .system("mute")
            let (engine, runner, clock) = makeEngine(config)
            button(engine, .volUp, down: true)
            button(engine, .volUp, down: false)
            engine.setActiveProfile("test.other-app")
            clock.advance(100)
            expect(runner.actions.isEmpty, "应用切换取消仍在双击窗口内等待的滚轮短按")
            button(engine, .volUp, down: true)
            button(engine, .volUp, down: false)
            clock.advance(80)
            expect(runner.actions == [scrollUp], "切换后新按压正常继承全局滚轮绑定")
        }

        return ok
    }

    /// 纯逻辑自测：用虚拟时钟模拟事件序列，断言产出的 action / layer 序列。
    /// 不依赖真实硬件或真实定时器。全部通过返回 true。
    static func selfCheck() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ msg: String) {
            if !cond { ok = false; print("[MappingEngine.selfCheck] FAIL: \(msg)") }
        }

        // 每个场景独立构建引擎，避免跨场景串扰。
        func makeEngine() -> (MappingEngine, RecordingRunner, RecordingDelegate, ManualClock) {
            let clock = ManualClock()
            let runner = RecordingRunner()
            let del = RecordingDelegate()
            let engine = MappingEngine(config: makeTestConfig(),
                                       runner: runner,
                                       delegate: del,
                                       dispatch: { $0() },
                                       scheduleAfter: { ms, work in clock.schedule(ms, work) })
            return (engine, runner, del, clock)
        }
        func down(_ e: MappingEngine, _ k: RemoteKey) { e.handle(ButtonEvent(key: k, isDown: true, timeNs: 0)) }
        func up(_ e: MappingEngine, _ k: RemoteKey)   { e.handle(ButtonEvent(key: k, isDown: false, timeNs: 0)) }

        // 场景 A：基础文字输入态保护返回键，Profile 写成 escape 也只能产出 Delete。
        do {
            let (e, r, _, c) = makeEngine()
            down(e, .back); c.advance(10); up(e, .back)
            expect(r.actions == [.keyStroke(key: "delete", mods: [])], "A protected delete tap immediate")
        }

        // 场景 B：基础方向即使 Profile 配了 double，也不等待窗口，立即保持光标移动。
        do {
            let (e, r, _, c) = makeEngine()
            down(e, .up); c.advance(10); up(e, .up)
            expect(r.actions == [.keyStroke(key: "up_arrow", mods: [])], "B protected arrow is immediate")
            c.advance(80)
            expect(r.actions == [.keyStroke(key: "up_arrow", mods: [])], "B no delayed extra action")
        }

        // 场景 C：基础方向的两次点按就是两次光标移动，不能变成 Profile 双击动作。
        do {
            let (e, r, _, c) = makeEngine()
            down(e, .up); c.advance(10); up(e, .up)
            c.advance(40)                              // 窗口内
            down(e, .up); c.advance(10); up(e, .up)
            c.advance(100)
            expect(r.actions == [.keyStroke(key: "up_arrow", mods: []),
                                 .keyStroke(key: "up_arrow", mods: [])],
                   "C double cannot replace base cursor movement")
        }

        // 场景 D：ok 长按进瞬时层1 → 无手势绑定的 down 走模式覆盖(k) → 松开回落。
        do {
            let (e, r, d, c) = makeEngine()
            down(e, .ok); c.advance(100)               // hold → 瞬时层1
            expect(d.layers == [1], "D layer 1 on hold")
            down(e, .down); c.advance(10); up(e, .down)
            up(e, .ok)                                 // 松开 ok → 回落
            expect(r.actions == [.keyStroke(key: "k", mods: ["right_option"])], "D layered tap = k")
            expect(d.layers == [1, 0], "D layer back to 0 on release")
        }

        // 场景 E：ok 按住 + 方向上 → 手势(mission_control)，抑制 ok.tap 与方向键动作。
        do {
            let (e, r, d, c) = makeEngine()
            down(e, .ok); c.advance(20)                // ok 按住，hold 未到
            down(e, .up)                               // 方向上 → 手势
            up(e, .up); up(e, .ok)
            c.advance(200)
            expect(r.actions == [.system("mission_control")], "E gesture only")
            expect(d.layers.isEmpty, "E no layer change")
        }

        // 场景 E2：用户按稳超过 holdMs 后再按方向，手势仍必须可用。
        do {
            let (e, r, d, c) = makeEngine()
            down(e, .ok); c.advance(120)               // 已进入瞬时模式
            down(e, .up); up(e, .up); up(e, .ok)
            expect(r.actions == [.system("mission_control")], "E2 gesture remains available after hold")
            expect(d.layers == [1, 0], "E2 mode still exits cleanly")
        }

        // 场景 E3：禁用手势或遇到旧配置里的不支持动作时，方向和 OK 保留原有按键语义。
        do {
            let (e, r, _, c) = makeEngine()
            var config = makeTestConfig()
            for unavailable: Action in [.none, .voice, .layerMomentary(1)] {
                config.profiles["com.example"] = ["ok": KeyBinding(gesture: ["up": unavailable])]
                e.setConfig(config)
                e.setActiveProfile("com.example")
                r.actions.removeAll()
                down(e, .ok); down(e, .up); up(e, .up); up(e, .ok)
                c.advance(200)
                expect(r.actions == [.keyStroke(key: "up_arrow", mods: []),
                                     .keyStroke(key: "return", mods: [])],
                       "E3 \(unavailable) suppresses the global gesture and preserves both key actions")
            }

            r.actions.removeAll()
            e.setActiveProfile(nil)
            down(e, .ok); down(e, .up); up(e, .up); up(e, .ok)
            expect(r.actions == [.system("mission_control")], "E3 global gesture stays active")
        }

        // 场景 F：tv 长按锁定层2，再长按解锁回层0；tv 的 tap(volume_up) 从不发。
        do {
            let (e, r, d, c) = makeEngine()
            down(e, .tv); c.advance(100); up(e, .tv)   // toggle → 层2
            down(e, .tv); c.advance(100); up(e, .tv)   // toggle → 层0
            expect(d.layers == [2, 0], "F toggle layer on/off")
            expect(r.actions.isEmpty, "F no tap fired while holding")
        }

        // 场景 F1：锁定层 20s 无操作自动退出；中途任意按键会重置计时。
        do {
            let (e, _, d, c) = makeEngine()
            down(e, .tv); c.advance(100); up(e, .tv)
            c.advance(Self.lockedLayerIdleMs - 1)
            expect(e.effectiveLayer == 2, "F1 layer remains before idle deadline")
            down(e, .volUp); up(e, .volUp)              // 活动重置 20s
            c.advance(Self.lockedLayerIdleMs - 1)
            expect(e.effectiveLayer == 2, "F1 activity restarts idle deadline")
            c.advance(1)
            expect(e.effectiveLayer == 0, "F1 idle timeout returns to base layer")
            expect(d.layers == [2, 0], "F1 idle timeout emits layerChanged(0)")
        }

        // 场景 F1b：调度中心内左右切 Space，Home/菜单短按发 Esc 退出。
        do {
            let (e, r, _, c) = makeEngine()
            TransientSystemUI.markMissionControlEntered()
            down(e, .left); up(e, .left)
            down(e, .right); up(e, .right)
            down(e, .home); c.advance(10); up(e, .home)
            expect(r.actions == [.system("space_left"), .system("space_right"),
                                 .keyStroke(key: "escape", mods: [])],
                   "F1b directions switch Spaces and Home exits Mission Control")
            TransientSystemUI.clearMissionControlExit()
        }

        // 场景 F2：基础态的覆盖规则——
        //   · OK 短按：per-app 显式声明放行（飞书 ⌘+Enter 发送这类需求）；
        //   · back 与 OK 双击：仍然一律受保护，overlay 改不动；
        //   · 长按清空返回仍只由 deleteAllOnHold 显式开启。
        do {
            var cfg = makeTestConfig()
            cfg.profiles["com.example.unsafe"] = [
                "ok": KeyBinding(tap: .shell("unsafe-ok"), double: .shell("unsafe-ok-double")),
                "back": KeyBinding(tap: .shell("unsafe-back"), hold: .shell("unsafe-hold"),
                                   double: .shell("unsafe-back-double")),
            ]
            let c = ManualClock()
            let r = RecordingRunner()
            let e = MappingEngine(config: cfg, runner: r, delegate: nil,
                                  dispatch: { $0() }, scheduleAfter: { ms, work in c.schedule(ms, work) })
            e.setActiveProfile("com.example.unsafe")
            down(e, .ok); c.advance(10); up(e, .ok)
            down(e, .back); c.advance(10); up(e, .back)
            // OK 立即产出 overlay 的 tap（没有等满 doubleMs）——同时证明 ok.double 被吞：
            // 若 double 生效，tap 会被推迟到双击窗口结束。
            expect(r.actions == [.shell("unsafe-ok"),
                                 .keyStroke(key: "delete", mods: [])],
                   "F2 per-app OK tap 生效、back 仍受保护、OK double 仍被吞")

            // global 改不动基础语义：同样的 tap 写在 global 上必须无效。
            do {
                var g = cfg
                g.profiles["global"]?["ok"]?.tap = .shell("global-ok")
                g.profiles["com.example.unsafe"] = nil
                let c2 = ManualClock()
                let r2 = RecordingRunner()
                let e2 = MappingEngine(config: g, runner: r2, delegate: nil,
                                       dispatch: { $0() }, scheduleAfter: { ms, work in c2.schedule(ms, work) })
                down(e2, .ok); c2.advance(10); up(e2, .ok)
                expect(r2.actions == [.keyStroke(key: "return", mods: [])],
                       "F2 global 的 OK tap 仍被基础态保护挡下")
            }

            cfg.settings.deleteAllOnHold = true
            e.setConfig(cfg)
            down(e, .back); c.advance(100); up(e, .back)
            expect(r.actions.last == .macro(steps: [
                .action(.keyStroke(key: "a", mods: ["left_cmd"])),
                .action(.keyStroke(key: "delete", mods: [])),
            ]), "F2 delete-all hold requires explicit setting")
        }

        // 场景 G：App Profile 只覆盖 OK.tap 时，仍继承 global 的 OK.gesture。
        do {
            var cfg = makeTestConfig()
            cfg.profiles["com.example.app"] = ["ok": KeyBinding(tap: .keyStroke(key: "space", mods: []))]
            let clock = ManualClock()
            let runner = RecordingRunner()
            let engine = MappingEngine(config: cfg, runner: runner, delegate: nil,
                                       dispatch: { $0() },
                                       scheduleAfter: { ms, work in clock.schedule(ms, work) })
            engine.setActiveProfile("com.example.app")
            down(engine, .ok); clock.advance(20); down(engine, .up)
            up(engine, .up); up(engine, .ok)
            expect(runner.actions == [.system("mission_control")], "G profile slot overlay inherits gesture")
        }

        if ok { print("[MappingEngine.selfCheck] all scenarios passed") }
        return ok
    }

    /// 基础方向键的连发与输入 generation 使用虚拟调度测试。
    static func directionRepeatSelfCheck() -> Bool {
        var passed = true
        func expect(_ condition: Bool, _ message: String) {
            if !condition {
                passed = false
                print("[MappingEngine.directionRepeatSelfCheck] FAIL: \(message)")
            }
        }

        var granted = true
        let gate = KeyInputGate { granted }
        let clock = ManualClock()
        let runner = RecordingRunner()
        var input: [() -> Void] = []
        var overlayEvents: [() -> Void] = []
        let engine = MappingEngine(config: makeTestConfig(), runner: runner, delegate: nil,
                                   dispatch: { input.append($0) },
                                   scheduleAfter: { clock.schedule($0, $1) },
                                   mainDispatch: { overlayEvents.append($0) },
                                   inputGate: gate, now: { clock.time })
        let arrow = Action.keyStroke(key: "up_arrow", mods: [])
        func drain() {
            while !input.isEmpty { input.removeFirst()() }
        }
        func event(_ key: RemoteKey, _ down: Bool) {
            engine.handle(ButtonEvent(key: key, isDown: down, timeNs: 0))
            drain()
        }

        event(.up, true)
        expect(runner.actions.isEmpty, "entry stays closed until the input generation opens")
        expect(gate.open(), "authorized generation opens")
        event(.up, true)
        expect(runner.actions == [arrow], "arrow fires on down")
        event(.up, true)
        clock.advance(repeatDelayMs - 1)
        expect(runner.actions == [arrow], "duplicate down does not restart or emit")
        clock.advance(1)
        expect(runner.actions == [arrow, arrow], "first repeat follows the delay")
        clock.advance(repeatIntervalMs)
        expect(runner.actions.count == 3, "repeat cadence")
        expect(runner.arrowRepeats == [false, true, true], "initial arrow and software repeats use distinct flags")
        event(.up, false)
        clock.advance(1_000)
        expect(runner.actions.count == 3, "key up cancels repeat")

        runner.actions.removeAll()
        event(.up, true)
        clock.advance(10_000)
        expect(runner.actions.count == 1 + maxRepeatsPerPress, "missing key up reaches a finite cap")
        engine.cancelDirectionPress(.up, token: gate.token)
        event(.up, true)
        expect(runner.actions.count == 2 + maxRepeatsPerPress, "reset allows the next press without key up")
        event(.up, false)

        runner.actions.removeAll()
        event(.up, true)
        event(.ok, true)
        event(.right, true)
        event(.right, false)
        event(.ok, false)
        clock.advance(1_000)
        expect(runner.actions == [arrow, .keyStroke(key: "right_arrow", mods: [])],
               "OK gesture cancels software repeat and still dispatches its binding")
        event(.up, false)

        runner.actions.removeAll()
        event(.up, true)
        engine.setSuspended(true)
        drain()
        clock.advance(1_000)
        expect(runner.actions == [arrow], "pause clears repeat state")
        engine.setSuspended(false)
        drain()

        for reason in ["设备移除", "系统睡眠", "停止"] {
            runner.actions.removeAll()
            event(.up, true)
            gate.close()
            engine.resetInputState(reason: reason)
            expect(gate.open(), "subsequent generation opens")
            drain()
            clock.advance(1_000)
            expect(runner.actions == [arrow], "reset and reopen invalidate an old repeat (\(reason))")
        }

        runner.actions.removeAll()
        event(.up, true)
        event(.tv, true)
        granted = false
        clock.advance(repeatDelayMs)
        expect(gate.token == nil && runner.actions == [arrow], "revocation invalidates hold and repeat")
        granted = true
        event(.back, true)
        event(.back, false)
        expect(runner.actions == [arrow], "regrant waits for a new verified generation")

        engine.resetInputState(reason: "权限失效")
        expect(gate.open(), "verified regrant opens a new generation")
        engine.handle(ButtonEvent(key: .menu, isDown: true, timeNs: 0))
        gate.close()
        expect(gate.open(), "replacement generation opens")
        drain()
        clock.advance(2_000)
        expect(overlayEvents.isEmpty && runner.actions == [arrow], "queued input cannot cross generations")

        var captured = 0
        var overlayPressIsCurrent: (@Sendable () -> Bool)?
        engine.setOverlayCapture { _, isCurrent in
            captured += 1
            overlayPressIsCurrent = isCurrent
        }
        event(.up, true)
        expect(overlayEvents.count == 1, "overlay receives the physical direction event")
        overlayEvents.forEach { $0() }
        overlayEvents.removeAll()
        expect(captured == 1 && overlayPressIsCurrent?() == true, "overlay timer can validate its starting press")
        event(.up, false)
        gate.close()
        expect(gate.open(), "overlay can continue with a new verified generation")
        overlayEvents.forEach { $0() }
        overlayEvents.removeAll()
        expect(captured == 1 && overlayPressIsCurrent?() == false, "old overlay callbacks and timers stay invalid")

        var escapes = 0
        engine.onEscapeHatch = { escapes += 1 }
        event(.menu, true)
        clock.advance(Self.escapeHoldMs)
        gate.close()
        overlayEvents.forEach { $0() }
        expect(escapes == 1, "escape that already cleared capture still closes the UI")
        return passed
    }

    /// 浮层打开时原始事件全部转交 handler，关闭后恢复普通映射。
    static func uiCaptureSelfCheck() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ msg: String) {
            if !cond { ok = false; print("[MappingEngine.uiCaptureSelfCheck] FAIL: \(msg)") }
        }
        let clock = ManualClock()
        let runner = RecordingRunner()
        let engine = MappingEngine(config: makeTestConfig(),
                                   runner: runner,
                                   delegate: nil,
                                   dispatch: { $0() },
                                   scheduleAfter: { ms, work in clock.schedule(ms, work) },
                                   mainDispatch: { $0() })
        func down(_ k: RemoteKey) { engine.handle(ButtonEvent(key: k, isDown: true, timeNs: 0)) }
        func up(_ k: RemoteKey)   { engine.handle(ButtonEvent(key: k, isDown: false, timeNs: 0)) }

        // 1) 打开浮层前正常分发。
        down(.back); clock.advance(10); up(.back)
        expect(runner.actions == [.keyStroke(key: "delete", mods: [])], "1 捕获前正常 tap")
        runner.actions.removeAll()

        // 2) 打开浮层后事件全部转交 handler。
        var captured: [String] = []
        engine.setOverlayCapture { ev, _ in captured.append("\(ev.key.rawValue)\(ev.isDown ? "↓" : "↑")") }
        down(.left); up(.left); down(.ok); up(.ok); down(.menu); up(.menu)
        clock.advance(500)
        expect(runner.actions.isEmpty, "2 捕获期间无动作分发")
        expect(captured == ["left↓", "left↑", "ok↓", "ok↑", "menu↓", "menu↑"], "2 事件全量转交浮层")

        // 3) 关闭浮层：恢复正常分发。
        engine.setOverlayCapture(nil)
        down(.back); clock.advance(10); up(.back)
        expect(runner.actions == [.keyStroke(key: "delete", mods: [])], "4 关闭后恢复分发")

        if ok { print("[MappingEngine.uiCaptureSelfCheck] passed") }
        return ok
    }

    /// resetInputState 加固自测：瞬时层回落、OK 物理态清除、在途定时器作废、孤儿 keyUp 无副作用。
    /// 基础态 per-app 覆盖的端到端自测：用【真实默认配置】（含飞书预设）走完
    /// setActiveProfile → 按 OK → 产出动作 的完整链路，钉死用户的实际场景。
    /// 单独成一条是因为 makeTestConfig 是简化配置，测不到预设与引擎规则的接缝。
    static func baseOverrideSelfCheck() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ msg: String) {
            if !cond { ok = false; print("[MappingEngine.baseOverrideSelfCheck] FAIL: \(msg)") }
        }
        let clock = ManualClock()
        let runner = RecordingRunner()
        let engine = MappingEngine(config: defaultConfig(),
                                   runner: runner,
                                   delegate: nil,
                                   dispatch: { $0() },
                                   scheduleAfter: { ms, work in clock.schedule(ms, work) })
        func tapOK() {
            engine.handle(ButtonEvent(key: .ok, isDown: true, timeNs: 0))
            clock.advance(10)
            engine.handle(ButtonEvent(key: .ok, isDown: false, timeNs: 0))
        }
        // 飞书：OK = ⌘Return（飞书设置为「⌘+Enter 发送」时才发得出去）。
        engine.setActiveProfile("com.electron.lark")
        tapOK()
        expect(runner.actions == [.keyStroke(key: "return", mods: ["left_cmd"])],
               "飞书 OK 产出 ⌘Return，实得 \(runner.actions)")
        // 切走后立刻回到基础语义，不残留上一个 App 的覆盖。
        runner.actions.removeAll()
        engine.setActiveProfile("com.apple.TextEdit")
        tapOK()
        expect(runner.actions == [.keyStroke(key: "return", mods: [])],
               "切走后 OK 回到普通 Return，实得 \(runner.actions)")
        return ok
    }

    static func resetSelfCheck() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ msg: String) {
            if !cond { ok = false; print("[MappingEngine.resetSelfCheck] FAIL: \(msg)") }
        }
        let clock = ManualClock()
        let runner = RecordingRunner()
        let del = RecordingDelegate()
        let engine = MappingEngine(config: makeTestConfig(),
                                   runner: runner,
                                   delegate: del,
                                   dispatch: { $0() },
                                   scheduleAfter: { ms, work in clock.schedule(ms, work) })
        func down(_ k: RemoteKey) { engine.handle(ButtonEvent(key: k, isDown: true, timeNs: 0)) }
        func up(_ k: RemoteKey)   { engine.handle(ButtonEvent(key: k, isDown: false, timeNs: 0)) }

        // 1) ok 长按进瞬时层1 → reset（模拟睡眠）→ 层回落 0、okDown 清除、快照刷新。
        down(.ok); clock.advance(100)
        expect(engine.effectiveLayer == 1 && engine.okPhysicallyDown, "1 hold 后层1且 OK 按住")
        engine.resetInputState(reason: "test-sleep")
        expect(engine.effectiveLayer == 0 && !engine.okPhysicallyDown, "1 reset 后层0且 OK 状态清除")
        expect(del.layers == [1, 0], "1 reset 通知层回落")
        // 丢失的 keyUp 事后到达：无动作产出。
        up(.ok); clock.advance(300)
        expect(runner.actions.isEmpty, "1 reset 后孤儿 keyUp 无产出")

        // 2) 在途 hold 定时器被作废：tv 按下 → reset → 时间推进不触发 layerToggle。
        down(.tv)
        engine.resetInputState(reason: "test-cancel-hold")
        clock.advance(200)
        expect(del.layers == [1, 0], "2 reset 作废在途 hold 定时器")
        up(.tv); clock.advance(200)
        expect(runner.actions.isEmpty && del.layers == [1, 0], "2 作废后 up 亦无产出")

        // 3) reset 后正常按键流程不受影响。
        down(.back); clock.advance(10); up(.back)
        expect(runner.actions == [.keyStroke(key: "delete", mods: [])], "3 reset 后受保护 Delete 正常 tap")

        if ok { print("[MappingEngine.resetSelfCheck] passed") }
        return ok
    }

    /// 全局逃生键自测（P2）：长按菜单 1.5s 在锁定层/浮层捕获态/基础层三种状态下的行为，
    /// 以及提前松开不触发。
    static func escapeHatchSelfCheck() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ msg: String) {
            if !cond { ok = false; print("[MappingEngine.escapeHatchSelfCheck] FAIL: \(msg)") }
        }
        func makeEngine() -> (MappingEngine, RecordingRunner, RecordingDelegate, ManualClock) {
            let clock = ManualClock()
            let runner = RecordingRunner()
            let del = RecordingDelegate()
            let engine = MappingEngine(config: makeTestConfig(),
                                       runner: runner,
                                       delegate: del,
                                       dispatch: { $0() },
                                       scheduleAfter: { ms, work in clock.schedule(ms, work) },
                                       mainDispatch: { $0() })
            return (engine, runner, del, clock)
        }
        func down(_ e: MappingEngine, _ k: RemoteKey) { e.handle(ButtonEvent(key: k, isDown: true, timeNs: 0)) }
        func up(_ e: MappingEngine, _ k: RemoteKey)   { e.handle(ButtonEvent(key: k, isDown: false, timeNs: 0)) }

        // 1) 锁定层 2（tv 长按 toggle）→ 长按菜单 1.5s → 强制回层 0，菜单松开无产出。
        do {
            let (e, r, d, c) = makeEngine()
            down(e, .tv); c.advance(100); up(e, .tv)          // toggle → 层2
            expect(d.layers == [2], "1 先进锁定层2")
            down(e, .menu); c.advance(1500)
            expect(e.effectiveLayer == 0, "1 逃生后回到层0")
            expect(d.layers == [2, 0], "1 逃生通知 layerChanged(0)")
            up(e, .menu); c.advance(500)
            expect(r.actions.isEmpty, "1 逃生消费菜单按压，松开无产出")
        }

        // 2) 浮层捕获态 → 逃生清捕获 + UI 钩子被调 + 层通知补发（层本就 0）。
        do {
            let (e, _, d, c) = makeEngine()
            var hatchFired = 0
            e.onEscapeHatch = { hatchFired += 1 }
            down(e, .menu)
            c.advance(350)
            e.setOverlayCapture { _, _ in }
            expect(e.overlayHandler != nil, "2 菜单按住期间进入捕获态")
            c.advance(1150)
            expect(e.overlayHandler == nil, "2 逃生清除捕获态")
            expect(hatchFired == 1, "2 UI 关浮层钩子被调一次")
            expect(d.layers == [0], "2 层本为0仍补发 layerChanged(0)")
            up(e, .menu)
        }

        // 3) 提前松开（<1.5s）不触发逃生；锁定层保持。
        do {
            let (e, _, d, c) = makeEngine()
            down(e, .tv); c.advance(100); up(e, .tv)          // 层2
            down(e, .menu); c.advance(1000); up(e, .menu)
            c.advance(1000)                                   // 在途定时器到点但令牌已作废
            expect(d.layers == [2], "3 提前松开不逃生，层保持")
        }

        // 4) 瞬时层（OK 按住）期间逃生：层清零；OK 后续松开不再补层回落通知。
        do {
            let (e, _, d, c) = makeEngine()
            down(e, .ok); c.advance(100)                      // 瞬时层1
            expect(d.layers == [1], "4 瞬时层1就绪")
            down(e, .menu); c.advance(1500)
            expect(d.layers == [1, 0], "4 逃生清瞬时层")
            up(e, .menu); up(e, .ok); c.advance(500)
            expect(d.layers == [1, 0], "4 OK 松开无重复层通知")
        }

        if ok { print("[MappingEngine.escapeHatchSelfCheck] passed") }
        return ok
    }

    /// 暂停遥控自测：suspend 清层/丢事件/钩子单发幂等，resume 恢复正常分发。
    static func suspendSelfCheck() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ msg: String) {
            if !cond { ok = false; print("[MappingEngine.suspendSelfCheck] FAIL: \(msg)") }
        }
        let clock = ManualClock()
        let runner = RecordingRunner()
        let del = RecordingDelegate()
        let engine = MappingEngine(config: makeTestConfig(),
                                   runner: runner,
                                   delegate: del,
                                   dispatch: { $0() },
                                   scheduleAfter: { ms, work in clock.schedule(ms, work) },
                                   mainDispatch: { $0() })
        var hooks: [Bool] = []
        engine.onSuspendChanged = { hooks.append($0) }
        func down(_ k: RemoteKey) { engine.handle(ButtonEvent(key: k, isDown: true, timeNs: 0)) }
        func up(_ k: RemoteKey)   { engine.handle(ButtonEvent(key: k, isDown: false, timeNs: 0)) }

        // 1) 锁定层 2 时暂停：层回落 0、钩子收到 true。
        down(.tv); clock.advance(100); up(.tv)              // toggle → 层2
        expect(del.layers == [2], "1 先进层2")
        engine.setSuspended(true)
        expect(engine.isSuspended, "1 isSuspended=true")
        expect(del.layers == [2, 0], "1 暂停清层回0")
        expect(hooks == [true], "1 钩子收到 true")

        // 2) 暂停期间事件全部丢弃（含在途定时器不再产生动作）。
        down(.back); clock.advance(10); up(.back)
        down(.menu); clock.advance(2000); up(.menu)         // 逃生跟踪也不生效
        expect(runner.actions.isEmpty, "2 暂停期间无任何动作产出")

        // 3) 重复 suspend(true) 幂等：钩子不重发、无状态副作用。
        engine.setSuspended(true)
        expect(hooks == [true], "3 同值设置不重发钩子")

        // 4) 恢复：钩子收到 false，正常分发回来。
        engine.setSuspended(false)
        expect(!engine.isSuspended && hooks == [true, false], "4 恢复态与钩子")
        down(.back); clock.advance(10); up(.back)
        expect(runner.actions == [.keyStroke(key: "delete", mods: [])], "4 恢复后正常 tap")

        if ok { print("[MappingEngine.suspendSelfCheck] passed") }
        return ok
    }
}
