import Foundation
import os

/// A generation ties queued input and timers to one verified device session.
/// Permission loss invalidates that generation even if permission returns before polling.
final class KeyInputGate: @unchecked Sendable {
    private struct State {
        var generation: UInt64 = 0
        var isOpen = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let permissionsGranted: () -> Bool

    init(permissionsGranted: @escaping () -> Bool) {
        self.permissionsGranted = permissionsGranted
    }

    var token: UInt64? {
        state.withLock { $0.isOpen ? $0.generation : nil }
    }

    @discardableResult
    func open() -> Bool {
        guard permissionsGranted() else {
            close()
            return false
        }
        state.withLock {
            $0.generation &+= 1
            $0.isOpen = true
        }
        return true
    }

    func close() {
        state.withLock { $0.isOpen = false }
    }

    func allows(_ token: UInt64) -> Bool {
        guard self.token == token else { return false }
        if !permissionsGranted() {
            state.withLock { if $0.generation == token { $0.isOpen = false } }
            return false
        }
        return self.token == token
    }
}

struct KeyPressFilter {
    enum Decision {
        case ignore, forward, recover
    }

    // Use the gap since the last report. A stream of duplicate downs must never
    // start another repeat sequence, even after the engine reaches its cap.
    static let directionQuietNs: UInt64 = 4_000_000_000
    private var lastDown: [RemoteKey: UInt64] = [:]

    mutating func accept(_ event: ButtonEvent) -> Decision {
        guard event.isDown else {
            return lastDown.removeValue(forKey: event.key) == nil ? .ignore : .forward
        }
        let previous = lastDown.updateValue(event.timeNs, forKey: event.key)
        guard let previous else { return .forward }
        if event.key.isDirection, event.timeNs >= previous,
           event.timeNs - previous >= Self.directionQuietNs {
            return .recover
        }
        return .ignore
    }

    mutating func reset() { lastDown.removeAll() }
}

/// Main-run-loop lifecycle for the passive listener and device-scoped mapping.
final class KeyInputService: HIDEngineDelegate, @unchecked Sendable {
    static func permissionsGranted() -> Bool {
        EnvironmentCheck.accessibility().state == .granted
            && EnvironmentCheck.inputMonitoring().state == .granted
    }

    private let target: KeyMapperApp
    private let health: HealthMonitor
    private let remapper = KeyRemapper { log("HID \($0)") }
    private let mappingQueue = DispatchQueue(label: "com.miremote.hid-mapping", qos: .userInitiated)

    private enum MappingWork {
        case verify(UInt64), install, restore
    }

    final class RepairBatches {
        private var queued: [(Bool) -> Void] = []
        private var inFlight: [(Bool) -> Void] = []

        var hasQueued: Bool { !queued.isEmpty }

        func enqueue(_ completion: @escaping (Bool) -> Void) {
            queued.append(completion)
        }

        func begin() {
            // 只让本轮开始前到达的请求使用这次读回。
            inFlight = queued
            queued.removeAll()
        }

        func finish(_ success: Bool) {
            let callbacks = inFlight
            inFlight.removeAll()
            callbacks.forEach { $0(success) }
        }

        func retry() {
            queued.insert(contentsOf: inFlight, at: 0)
            inFlight.removeAll()
        }

        func cancel() {
            let callbacks = inFlight + queued
            inFlight.removeAll()
            queued.removeAll()
            callbacks.forEach { $0(false) }
        }
    }

    private static let retryDelay = DispatchTimeInterval.seconds(5)
    private static let verificationInterval = DispatchTimeInterval.seconds(30)

    // Listener, scheduling, and gate transitions stay on the main run loop.
    private var mappingInProgress = false
    private var mappingRevision: UInt64 = 0
    private var wantsInput = false
    private var retryAfter: DispatchTime = .now()
    private let repairs = RepairBatches()
    private lazy var reader = HIDEngine(delegate: self)
    private var timer: Timer?
    private var running = false
    private var sleeping = false
    private var suspended = false
    private var listening = false
    private var mappingActive = false
    private var pressed = KeyPressFilter()
    private var nextMappingCheck: DispatchTime = .now()
    private var gate: KeyInputGate { target.inputGate }

    init(target: KeyMapperApp, health: HealthMonitor) {
        self.target = target
        self.health = health
    }

    func start() {
        running = true
        reader.onDevicesChanged = { [weak self] in
            guard let self else { return }
            self.closeInput(reason: "HID 设备变化")
            DispatchQueue.main.async { [weak self] in self?.refresh() }
        }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        refresh()
    }

    func stop() -> Bool {
        running = false
        closeInput(reason: "按键服务停止")
        timer?.invalidate()
        timer = nil
        repairs.cancel()
        // Normal process exit waits for cleanup, including any pending write.
        let restored = mappingQueue.sync { remapper.restore() || remapper.restore() }
        if !restored { log("F21 映射未能恢复，请断开并重新连接蓝牙遥控器") }
        stopReader()
        return restored
    }

    func setSleeping(_ sleeping: Bool) {
        self.sleeping = sleeping
        refresh()
    }

    func setSuspended(_ suspended: Bool) {
        self.suspended = suspended
        refresh()
    }

    func repairMapping(completion: @escaping (Bool) -> Void) {
        repairs.enqueue(completion)
        refresh()
    }

    private var inputReady: Bool {
        running && listening && reader.hasDevice && !sleeping && !suspended
            && !target.engine.isSuspended && Self.permissionsGranted()
    }

    private func refresh() {
        guard running else {
            repairs.cancel()
            return
        }
        if !sleeping, Self.permissionsGranted() {
            if !listening {
                listening = reader.start()
                health.setListenerAlive(listening)
            }
        } else {
            // Close the gate before tearing down the listener.
            if wantsInput || mappingActive {
                wantsInput = false
                closeInput(reason: sleeping ? "系统睡眠" : "按键权限失效")
            }
            stopReader()
        }

        let ready = inputReady
        if wantsInput != ready || (mappingActive && gate.token == nil) {
            wantsInput = ready
            closeInput(reason: "按键通道变化")
        }
        if !ready { repairs.cancel() }

        let now = DispatchTime.now()
        guard running, !mappingInProgress, now >= retryAfter,
              now >= nextMappingCheck || repairs.hasQueued else { return }
        let work: MappingWork
        if !ready {
            work = .restore
        } else if let token = gate.token, mappingActive {
            work = .verify(token)
        } else {
            work = .install
        }

        let revision = mappingRevision
        mappingInProgress = true
        repairs.begin()
        mappingQueue.async { [self] in
            let success: Bool
            switch work {
            case .verify: success = remapper.verify()
            case .install: success = remapper.restore() && remapper.install()
            case .restore: success = remapper.restore()
            }
            DispatchQueue.main.async { self.finishMapping(work, revision: revision, success: success) }
        }
    }

    private func finishMapping(_ work: MappingWork, revision: UInt64, success: Bool) {
        let obsolete = revision != mappingRevision
        defer {
            mappingInProgress = false
            if running && (obsolete || repairs.hasQueued) { refresh() }
        }
        guard running else { return }
        let now = DispatchTime.now()
        guard !obsolete else {
            if !success { retryAfter = now + Self.retryDelay }
            repairs.finish(false)
            return
        }

        let verified: Bool
        switch work {
        case .verify(let token):
            verified = success && inputReady && gate.allows(token)
        case .install:
            verified = success && inputReady && gate.open()
            if verified {
                reader.discardEventsBefore = mach_absolute_time()
                mappingActive = true
                health.setMappingInstalled(true)
            }
        case .restore:
            verified = false
        }

        if verified {
            nextMappingCheck = now + Self.verificationInterval
            repairs.finish(true)
            return
        }

        // A failed read or restore ends this pass. Keep the remapper's ownership
        // and give the next pass time to recover before touching the table again.
        closeInput(reason: "设备映射未验证")
        let settled: Bool
        if case .restore = work { settled = success } else { settled = false }
        retryAfter = settled ? now : now + Self.retryDelay
        nextMappingCheck = settled ? now + Self.verificationInterval : retryAfter
        // An explicit repair can wait for a failed verification's rebuild.
        if case .verify = work, inputReady {
            repairs.retry()
        } else {
            repairs.finish(false)
        }
    }

    private func stopReader() {
        guard listening else { return }
        reader.stop()
        listening = false
        health.setListenerAlive(false)
    }

    private func closeInput(reason: String) {
        mappingRevision &+= 1
        nextMappingCheck = .now()
        gate.close()
        if mappingActive {
            mappingActive = false
            pressed.reset()
            target.engine.resetInputState(reason: reason)
            MouseMode.shared.deactivate()
            health.setMappingInstalled(false)
            target.onInputClosed?()
        }
    }

    func hidLog(_ message: String) { target.hidLog(message) }

    func hidButton(_ event: ButtonEvent) {
        target.onButtonEvent?(event)
        guard let token = gate.token, gate.allows(token) else {
            if mappingActive { refresh() }
            return
        }
        switch pressed.accept(event) {
        case .ignore: return
        case .recover: target.engine.cancelDirectionPress(event.key, token: token)
        case .forward: break
        }
        target.hidButton(event)
    }
}
