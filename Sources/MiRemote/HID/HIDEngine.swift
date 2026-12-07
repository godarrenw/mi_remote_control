import Foundation
import IOKit.hid

/// M2 HID 按键引擎。
///
/// 通过 `IOHIDManager` 匹配小米遥控器（VID 0x2717 / PID 0x32B8），把键盘页
/// (usagePage 0x07) 的原始按键翻译成 `RemoteKey`，经 `HIDEngineDelegate` 上报。
///
/// 打开策略：直接 `kIOHIDOptionsTypeNone` 监听模式。
/// 实机已证实 macOS 禁止用户态 seize 蓝牙键盘（0xE00002C1）；且对同一
/// IOHIDManager「seize 失败 → Close → 重开」后，重开虽返回 success，
/// 已枚举设备却不会真正重新打开——InputValue 回调永远收不到事件
/// （即交接文档记录的 back 键 0xF1 事件数=0 的根因）。
/// KeyRemapper 负责设备限定的 F21 映射。
///
/// `@unchecked Sendable`: IOHIDManager 的回调在我们调度的 runloop 线程上执行
/// （这里是主 runloop），与生命周期操作串行。
final class HIDEngine: @unchecked Sendable {

    private static var vendorID: Int  { RemoteIdentity.vendorID }
    private static var productID: Int { RemoteIdentity.productID }
    private static let keyboardUsagePage: UInt32 = 0x07
    /// 探针发现的噪声元素 usage（-1），需忽略。
    private static let noiseUsage: UInt32 = 0xFFFFFFFF

    private weak var delegate: HIDEngineDelegate?
    private var manager: IOHIDManager?

    private var devices: Set<ObjectIdentifier> = []
    var hasDevice: Bool { !devices.isEmpty }
    var onDevicesChanged: (() -> Void)?
    var discardEventsBefore: UInt64 = 0

    init(delegate: HIDEngineDelegate?) {
        self.delegate = delegate
    }

    // MARK: - 生命周期

    func start() -> Bool {
        guard manager == nil else { return true }

        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(IOOptionBits(kIOHIDOptionsTypeNone)))
        self.manager = mgr

        let match: [String: Any] = [
            kIOHIDVendorIDKey as String:  Self.vendorID,
            kIOHIDProductIDKey as String: Self.productID,
        ]
        IOHIDManagerSetDeviceMatching(mgr, match as CFDictionary)

        // self 以 unretained opaque 指针传进 C 回调；HIDEngine 生命周期覆盖 manager。
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputValueCallback(mgr, HIDEngine.inputValueCallback, ctx)
        IOHIDManagerRegisterDeviceMatchingCallback(mgr, HIDEngine.deviceMatchedCallback, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(mgr, HIDEngine.deviceRemovedCallback, ctx)

        // .commonModes：GUI 模式下主 runloop 常处于事件追踪等非 default 模式
        // （拖动窗口/菜单打开时），default 模式会饿死 IOHID 回调——用 common modes 保回调不断流。
        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)

        // 只走监听模式，绝不 seize——失败后 Close 重开会让 manager 收不到任何事件。
        let ret = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        guard ret == kIOReturnSuccess else {
            delegate?.hidLog(String(format: "HID: 打开失败 0x%08X（需要输入监控权限？）", ret))
            stop()
            return false
        }
        delegate?.hidLog("HID: 监听模式已打开")
        return true
    }

    func stop() {
        guard let mgr = manager else { return }
        IOHIDManagerUnscheduleFromRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        manager = nil
        devices.removeAll()
    }

    // MARK: - 事件处理（回调线程）

    private func handleInputValue(_ value: IOHIDValue) {
        guard IOHIDValueGetTimeStamp(value) >= discardEventsBefore else { return }
        let element = IOHIDValueGetElement(value)
        let usagePage = IOHIDElementGetUsagePage(element)
        guard usagePage == Self.keyboardUsagePage else { return }

        let usage = IOHIDElementGetUsage(element)
        // 探针噪声：usage=0xFFFFFFFF(-1) 的元素直接丢弃。
        guard usage != Self.noiseUsage else { return }

        let isDown = IOHIDValueGetIntegerValue(value) != 0

        guard let key = RemoteKey.usageMap[usage] else {
            delegate?.hidLog(String(format: "HID: 未知 usage 0x%02X (down=%@)", usage, isDown ? "1" : "0"))
            return
        }

        let event = ButtonEvent(key: key, isDown: isDown, timeNs: DispatchTime.now().uptimeNanoseconds)
        delegate?.hidButton(event)
    }

    private func handleDeviceMatched(_ device: IOHIDDevice) {
        delegate?.hidLog("HID: 设备接入")
        if devices.insert(ObjectIdentifier(device)).inserted { onDevicesChanged?() }
    }

    private func handleDeviceRemoved(_ device: IOHIDDevice) {
        delegate?.hidLog("HID: 设备移除")
        if devices.remove(ObjectIdentifier(device)) != nil { onDevicesChanged?() }
    }

    // MARK: - C 回调蹦床（无捕获，可转 @convention(c) 指针）

    private static let inputValueCallback: IOHIDValueCallback = { context, result, _, value in
        guard result == kIOReturnSuccess, let context else { return }
        let engine = Unmanaged<HIDEngine>.fromOpaque(context).takeUnretainedValue()
        engine.handleInputValue(value)
    }

    private static let deviceMatchedCallback: IOHIDDeviceCallback = { context, result, _, device in
        guard result == kIOReturnSuccess, let context else { return }
        let engine = Unmanaged<HIDEngine>.fromOpaque(context).takeUnretainedValue()
        engine.handleDeviceMatched(device)
    }

    private static let deviceRemovedCallback: IOHIDDeviceCallback = { context, _, _, device in
        guard let context else { return }
        let engine = Unmanaged<HIDEngine>.fromOpaque(context).takeUnretainedValue()
        engine.handleDeviceRemoved(device)
    }
}
