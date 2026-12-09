import Foundation
import CoreAudio

/// 语音会话期间把系统默认输入设备切到 BlackHole，结束后还原。
/// 这样跟随系统默认麦克风的应用（豆包输入法等）无需任何手动设置。
enum DefaultInput {

    private static var selection = DefaultInputSelection()
    private static let stateLock = NSLock()

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector,
                                   mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    static func currentDefault() -> AudioDeviceID? {
        var addr = address(kAudioHardwarePropertyDefaultInputDevice)
        var dev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev)
        return st == noErr && dev != 0 ? dev : nil
    }

    static func setDefault(_ dev: AudioDeviceID) -> Bool {
        var addr = address(kAudioHardwarePropertyDefaultInputDevice)
        var d = dev
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
                                          UInt32(MemoryLayout<AudioDeviceID>.size), &d) == noErr
    }

    /// 按名字前缀找有输入流的设备
    static func findInputDevice(named prefix: String) -> AudioDeviceID? {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return nil }
        var devs = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devs) == noErr else { return nil }

        for dev in devs {
            // 有输入流？
            var streamAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                        mScope: kAudioDevicePropertyScopeInput,
                                                        mElement: kAudioObjectPropertyElementMain)
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(dev, &streamAddr, 0, nil, &streamSize) == noErr, streamSize > 0 else { continue }
            // 名字匹配
            var nameAddr = address(kAudioObjectPropertyName)
            var name: Unmanaged<CFString>?
            var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(dev, &nameAddr, 0, nil, &nameSize, &name) == noErr,
                  let cf = name?.takeRetainedValue() else { continue }
            if (cf as String).hasPrefix(prefix) { return dev }
        }
        return nil
    }

    static func engage(deviceName: String) -> Bool {
        stateLock.withLock {
            guard let target = findInputDevice(named: deviceName) else { return false }
            return selection.engage(target: target, current: currentDefault(), set: setDefault)
        }
    }

    @discardableResult
    static func restore() -> Bool {
        stateLock.withLock {
            selection.restore(current: currentDefault(), set: setDefault) != .retryNeeded
        }
    }
}

/// 只归还 MiRemote 切换后仍在使用的输入设备，用户改选时放弃旧设备。
struct DefaultInputSelection {
    enum RestoreOutcome: Equatable {
        case idle
        case restored
        case preservedUserSelection
        case retryNeeded
    }

    private var saved: (previous: AudioDeviceID, target: AudioDeviceID)?

    mutating func engage(target: AudioDeviceID, current: AudioDeviceID?,
                         set: (AudioDeviceID) -> Bool) -> Bool {
        guard let current else { return false }
        if current == target { return true }
        guard set(target) else { return false }
        let previous = saved.flatMap { $0.target == current ? $0.previous : nil } ?? current
        saved = (previous, target)
        return true
    }

    @discardableResult
    mutating func restore(current: AudioDeviceID?, set: (AudioDeviceID) -> Bool) -> RestoreOutcome {
        guard let saved else { return .idle }
        // 读取失败（nil）或切回失败时保留 saved，交由调用方按有界策略重试；仅确认用户改选才放弃旧设备。
        guard let current else { return .retryNeeded }
        guard current == saved.target else {
            self.saved = nil
            return .preservedUserSelection
        }
        guard set(saved.previous) else { return .retryNeeded }
        self.saved = nil
        return .restored
    }
}
