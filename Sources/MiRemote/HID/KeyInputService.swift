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
            DispatchQueue.main.async { [weak self] in _ = self?.refresh(force: true) }
        }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        refresh()
    }

    func stop() -> Bool {
        running = false
        let restored = closeInput(reason: "按键服务停止") || remapper.restore()
        if !restored { log("F21 映射未能恢复，请断开并重新连接蓝牙遥控器") }
        timer?.invalidate()
        timer = nil
        stopReader()
        return restored
    }

    func setSleeping(_ sleeping: Bool) {
        self.sleeping = sleeping
        refresh()
    }

    func setSuspended(_ suspended: Bool) {
        self.suspended = suspended
        refresh(force: true)
    }

    @discardableResult
    func refresh(force: Bool = false) -> Bool {
        guard running else { return false }
        guard !sleeping, Self.permissionsGranted() else {
            closeInput(reason: sleeping ? "系统睡眠" : "按键权限失效")
            stopReader()
            return false
        }

        if !listening {
            listening = reader.start()
            health.setListenerAlive(listening)
        }

        guard listening, reader.hasDevice, !suspended, !target.engine.isSuspended else {
            closeInput(reason: "按键通道等待")
            return false
        }
        if mappingActive, gate.token == nil {
            closeInput(reason: "按键权限失效")
            stopReader()
            return false
        }
        let now = DispatchTime.now()
        guard force || now >= nextMappingCheck else { return mappingActive }
        if mappingActive, remapper.verify() {
            nextMappingCheck = now + .seconds(30)
            return true
        }

        closeInput(reason: "正在验证设备映射")
        if remapper.install(), gate.open() {
            reader.discardEventsBefore = mach_absolute_time()
            mappingActive = true
            health.setMappingInstalled(true)
        } else {
            _ = remapper.restore()
        }
        nextMappingCheck = .now() + .seconds(mappingActive ? 30 : 5)
        return mappingActive
    }

    private func stopReader() {
        guard listening else { return }
        reader.stop()
        listening = false
        health.setListenerAlive(false)
    }

    @discardableResult
    private func closeInput(reason: String) -> Bool {
        gate.close()
        if mappingActive {
            mappingActive = false
            pressed.reset()
            target.engine.resetInputState(reason: reason)
            MouseMode.shared.deactivate()
            health.setMappingInstalled(false)
            nextMappingCheck = .now()
        }
        return remapper.restore()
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
