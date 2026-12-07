import Foundation
import CoreAudio
import AudioToolbox
import os

// 音频输出桥：把 ATVV 解码出的 16kHz Int16 单声道 PCM 实时播放到指定输出设备
// （典型用法：播到 "BlackHole 2ch"，由豆包输入法把它当麦克风识别成文字）。

// MARK: - CoreAudio 设备工具

private enum CoreAudioDevices {

    /// 枚举系统里所有音频设备的 AudioObjectID。
    static func allDeviceIDs() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize
        )
        guard status == noErr, dataSize > 0 else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: 0, count: count)
        status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &ids
        )
        guard status == noErr else { return [] }
        return ids
    }

    /// 该设备是否有输出流（>0 个输出通道）。
    static func hasOutputStreams(_ deviceID: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr,
              dataSize > 0 else { return false }

        let bufferList = UnsafeMutablePointer<AudioBufferList>.allocate(
            capacity: Int(dataSize) / MemoryLayout<AudioBufferList>.stride + 1
        )
        defer { bufferList.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, bufferList) == noErr
        else { return false }

        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        var channels: UInt32 = 0
        for buffer in buffers { channels += buffer.mNumberChannels }
        return channels > 0
    }

    private static func cfStringProperty(of deviceID: AudioObjectID,
                                         selector: AudioObjectPropertySelector) -> (value: CFString?, status: OSStatus) {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var ref: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &ref) { ptr -> OSStatus in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, ptr)
        }
        guard status == noErr, let cf = ref?.takeRetainedValue() else {
            return (nil, status == noErr ? -4 : status)
        }
        return (cf, noErr)
    }

    /// 设备名（kAudioObjectPropertyName）。
    static func name(of deviceID: AudioObjectID) -> String? {
        cfStringProperty(of: deviceID, selector: kAudioObjectPropertyName).value as String?
    }

    /// 设备 UID（kAudioDevicePropertyDeviceUID）。
    static func deviceUID(of deviceID: AudioObjectID) -> (value: CFString?, status: OSStatus) {
        cfStringProperty(of: deviceID, selector: kAudioDevicePropertyDeviceUID)
    }

    /// 所有带输出流的设备名。
    static func outputDeviceNames() -> [String] {
        allDeviceIDs()
            .filter { hasOutputStreams($0) }
            .compactMap { name(of: $0) }
    }

    /// 按名字前缀匹配第一个有输出流的设备。
    static func findOutputDevice(namePrefix: String) -> AudioObjectID? {
        for id in allDeviceIDs() where hasOutputStreams(id) {
            if let n = name(of: id), n.hasPrefix(namePrefix) {
                return id
            }
        }
        return nil
    }
}

// MARK: - 线程安全环形缓冲（单生产者/单消费者，Float 样本）

// C1：被音频 render 回调（@Sendable 闭包）捕获，内部所有可变状态由 NSLock 保护，
// 故标注 @unchecked Sendable —— 由锁而非编译器保证并发安全。
final class AudioPlaybackRingBuffer: @unchecked Sendable {
    private var storage: [Float]
    private let capacity: Int
    private var readIndex = 0
    private var writeIndex = 0
    private var fillCount = 0
    private var hadAudio = false
    private var silentReadsSinceAudio = 0
    private let lock = NSLock()

    init(capacity: Int) {
        self.capacity = capacity
        self.storage = [Float](repeating: 0, count: capacity)
    }

    /// 写入样本，缓冲满则丢弃最旧的（保证实时性，宁可丢老数据不阻塞）。
    func write(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        hadAudio = true
        silentReadsSinceAudio = 0
        for s in samples {
            storage[writeIndex] = s
            writeIndex = (writeIndex + 1) % capacity
            if fillCount == capacity {
                // 满了：覆盖，读指针跟进
                readIndex = (readIndex + 1) % capacity
            } else {
                fillCount += 1
            }
        }
    }

    /// 读取 count 个样本到 dst；不足部分补零（欠载不崩溃）。返回实际读到的有效样本数。
    @discardableResult
    func read(into dst: UnsafeMutablePointer<Float>, count: Int) -> Int {
        guard count > 0 else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        let available = min(count, fillCount)
        for i in 0..<available {
            dst[i] = storage[readIndex]
            readIndex = (readIndex + 1) % capacity
        }
        fillCount -= available
        if available < count {
            for i in available..<count { dst[i] = 0 }
        }
        if available > 0 {
            silentReadsSinceAudio = 0
        } else if hadAudio {
            silentReadsSinceAudio += 1
        }
        return available
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return fillCount
    }

    /// 是否已排空：无真实语音可直接停机；有语音则需等到 ring 见底且经过足够多静音缓冲回调，
    /// 确保已提交到 AudioQueue 预排队列中的尾音完整播放出去。
    func isDrained(requiredSilentReads: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard hadAudio else { return true }
        return fillCount == 0 && silentReadsSinceAudio >= requiredSilentReads
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        readIndex = 0
        writeIndex = 0
        fillCount = 0
        hadAudio = false
        silentReadsSinceAudio = 0
    }
}

// MARK: - AudioBridge

/// 把 16kHz Int16 单声道 PCM 实时播放到指定输出设备。
///
/// C1：start/stop 的状态迁移在 @Sendable 闭包里捕获 self，可变状态统一由串行 stateQueue
/// 串起来（render 回调只碰 ring），因此标注 @unchecked Sendable —— 由 stateQueue 保证隔离。
final class AudioBridge: PCMSink, @unchecked Sendable {

    static let queueBufferCount = 3
    static let queueBufferDurationSeconds = 0.02
    /// 至少等待队列全部预提交缓冲轮转一圈并追加 100ms 冲刷尾音，防止最后几十毫秒被截断。
    static let drainSilentBufferCount = queueBufferCount + 5

    private let deviceName: String?
    private var audioQueue: AudioQueueRef?
    private let ring: AudioPlaybackRingBuffer
    private var sourceSampleRate: Double = 16000
    private var isRunning = false

    // C4/S12：所有 started/stopped 状态迁移都排到这条串行 queue，化解二者竞态；
    // 排空+停引擎的阻塞工作再甩到 workQueue，绝不阻塞调用线程。
    private let stateQueue = DispatchQueue(label: "com.miremote.audiobridge.state")
    private let workQueue = DispatchQueue(label: "com.miremote.audiobridge.work", qos: .userInitiated)
    /// 每次状态迁移自增；停机的后台排空完成后据此判断期间是否又来了新的 start（来了则取消停机）。
    private var generation = 0
    private let activeGeneration = OSAllocatedUnfairLock(initialState: 0)

    /// - Parameter deviceName: 目标输出设备名前缀（如 "BlackHole 2ch"）；nil = 系统默认输出。
    init(deviceName: String?) {
        self.deviceName = deviceName
        // 几秒容量（按 16k 源速率算，实际以 float 存，容量给足）：4 秒
        self.ring = AudioPlaybackRingBuffer(capacity: 16000 * 4)
    }

    // MARK: PCMSink

    func streamStarted(sampleRate: Double) {
        stateQueue.async { [self] in
            // S12：新的 start 使任何在途的停机失效（下方 stopped 的后台任务会据 generation 放弃）。
            generation += 1
            activeGeneration.withLock { $0 = generation }
            guard !isRunning else { return }
            let effectiveRate = sampleRate > 0 ? sampleRate : 16000
            // 若上一次 stop 的后台排空尚未真正停机，直接复用仍在运行的同采样率播放队列。
            if audioQueue != nil {
                if sourceSampleRate == effectiveRate {
                    ring.clear()
                    isRunning = true
                    NSLog("[AudioBridge] 复用运行中的播放队列（取消上一次停机）")
                    return
                }
                disposeQueue()
            }
            sourceSampleRate = effectiveRate
            ring.clear()
            do {
                try start()
                isRunning = true
            } catch {
                NSLog("[AudioBridge] 启动失败: \(error)")
            }
        }
    }

    func write(_ samples: [Int16]) {
        // Int16 → Float [-1, 1]
        var floats = [Float](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            floats[i] = Float(samples[i]) / 32768.0
        }
        ring.write(floats)
    }

    func streamStopped() {
        // C4：调用线程只做一次非阻塞派发；排空+停引擎全部在后台执行。
        stateQueue.async { [self] in
            guard isRunning else { return }
            isRunning = false
            generation += 1
            let gen = generation
            activeGeneration.withLock { $0 = gen }

            workQueue.async { [self] in
                // 等 ring 见底且预提交进 AudioQueue 的尾音缓冲全部轮转播放完毕再停机；
                // 空会话（未写入音频）会立刻满足条件并零等待停机。
                let deadline = Date().addingTimeInterval(2.0)
                while !ring.isDrained(requiredSilentReads: Self.drainSilentBufferCount),
                      Date() < deadline,
                      activeGeneration.withLock({ $0 }) == gen {
                    Thread.sleep(forTimeInterval: Self.queueBufferDurationSeconds)
                }
                // 回到状态 queue 真正停机：期间若来了新的 start（generation 变了），取消本次停机。
                stateQueue.async { [self] in
                    guard gen == generation else {
                        NSLog("[AudioBridge] 停机被新的 start 取消")
                        return
                    }
                    disposeQueue()
                }
            }
        }
    }

    // MARK: 固定设备的播放队列

    deinit { disposeQueue() }

    private func disposeQueue() {
        if let queue = audioQueue {
            // 同步停止回调，随后才能释放回调使用的 ring。
            AudioQueueDispose(queue, true)
            audioQueue = nil
        }
    }

    private func start() throws {
        // AVAudioEngine 的 I/O 节点会跟随默认设备重配置，直接修改其底层 AUHAL
        // 无法保持显式输出绑定。AudioQueue 直接绑定设备 UID，与默认输入切换独立。
        var format = AudioStreamBasicDescription(
            mSampleRate: sourceSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0
        )
        var created: AudioQueueRef?
        try check(AudioQueueNewOutput(&format, { context, queue, buffer in
            guard let context else { return }
            let ring = Unmanaged<AudioPlaybackRingBuffer>.fromOpaque(context).takeUnretainedValue()
            let count = Int(buffer.pointee.mAudioDataBytesCapacity) / MemoryLayout<Float>.size
            ring.read(into: buffer.pointee.mAudioData.assumingMemoryBound(to: Float.self), count: count)
            buffer.pointee.mAudioDataByteSize = buffer.pointee.mAudioDataBytesCapacity
            AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
        }, Unmanaged.passUnretained(ring).toOpaque(), nil, nil, 0, &created), "创建播放队列")
        guard let queue = created else {
            throw NSError(domain: "AudioBridge", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "未创建播放队列"])
        }
        do {
            if let name = deviceName {
                guard let deviceID = CoreAudioDevices.findOutputDevice(namePrefix: name) else {
                    throw NSError(domain: "AudioBridge", code: -3,
                                  userInfo: [NSLocalizedDescriptionKey: "未找到输出设备 \(name)"])
                }
                let (maybeUID, uidStatus) = CoreAudioDevices.deviceUID(of: deviceID)
                try check(uidStatus, "读取输出设备 UID")
                guard let uid = maybeUID else {
                    throw NSError(domain: "AudioBridge", code: -4,
                                  userInfo: [NSLocalizedDescriptionKey: "输出设备 UID 为空"])
                }
                var unmanagedUID: Unmanaged<CFString>? = Unmanaged.passUnretained(uid)
                try withExtendedLifetime(uid) {
                    try withUnsafePointer(to: &unmanagedUID) { pointer in
                        try check(AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice,
                                                        pointer, UInt32(MemoryLayout<Unmanaged<CFString>?>.size)), "绑定输出设备")
                    }
                }
            }
            // 3 个 20ms 单声道缓冲；AudioQueue 负责向设备采样率/通道格式转换。
            let byteCount = UInt32(sourceSampleRate * Self.queueBufferDurationSeconds) * UInt32(MemoryLayout<Float>.size)
            for _ in 0..<Self.queueBufferCount {
                var allocated: AudioQueueBufferRef?
                try check(AudioQueueAllocateBuffer(queue, byteCount, &allocated), "分配播放缓冲")
                guard let buffer = allocated else {
                    throw NSError(domain: "AudioBridge", code: -2,
                                  userInfo: [NSLocalizedDescriptionKey: "未分配播放缓冲"])
                }
                memset(buffer.pointee.mAudioData, 0, Int(byteCount))
                buffer.pointee.mAudioDataByteSize = byteCount
                try check(AudioQueueEnqueueBuffer(queue, buffer, 0, nil), "提交播放缓冲")
            }
            try check(AudioQueueStart(queue, nil), "启动播放")
            audioQueue = queue
        } catch {
            AudioQueueDispose(queue, true)
            throw error
        }
    }

    private func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else {
            throw NSError(domain: "AudioBridge", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "\(operation)失败 (\(status))"])
        }
    }

    // MARK: 静态枚举

    /// 枚举所有输出设备名（给 CLI --list-audio-devices 用）。
    static func listOutputDevices() -> [String] {
        CoreAudioDevices.outputDeviceNames()
    }
}

// MARK: - WAVSink（调试用）

/// 把整段流写成 16-bit 单声道 WAV 文件（streamStopped 时落盘）。
final class WAVSink: PCMSink {
    private let url: URL
    private var sampleRate: Double = 16000
    private var samples: [Int16] = []
    private let lock = NSLock()

    init(url: URL) {
        self.url = url
    }

    func streamStarted(sampleRate: Double) {
        lock.lock()
        defer { lock.unlock() }
        self.sampleRate = sampleRate
        samples.removeAll(keepingCapacity: true)
    }

    func write(_ samples: [Int16]) {
        lock.lock()
        defer { lock.unlock() }
        self.samples.append(contentsOf: samples)
    }

    func streamStopped() {
        lock.lock()
        let snapshot = samples
        let sr = sampleRate
        lock.unlock()
        do {
            try Self.writeWAV(samples: snapshot, sampleRate: sr, to: url)
        } catch {
            NSLog("[WAVSink] 写文件失败: \(error)")
        }
    }

    func streamAborted() {
        lock.withLock { samples.removeAll(keepingCapacity: true) }
    }

    /// 手写 44 字节 WAV 头 + PCM 数据。
    private static func writeWAV(samples: [Int16], sampleRate: Double, to url: URL) throws {
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = UInt32(sampleRate) * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(samples.count * MemoryLayout<Int16>.size)
        let chunkSize = 36 + dataSize

        var data = Data()
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: Array("RIFF".utf8))
        appendLE(chunkSize)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        appendLE(UInt32(16))                    // fmt chunk 大小
        appendLE(UInt16(1))                     // PCM
        appendLE(channels)
        appendLE(UInt32(sampleRate))
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: Array("data".utf8))
        appendLE(dataSize)
        for s in samples { appendLE(s) }

        try data.write(to: url)
    }
}

// MARK: - TeeSink（广播）

/// 把 PCM 事件广播到多个 sink。
final class TeeSink: PCMSink {
    private let sinks: [PCMSink]

    init(_ sinks: [PCMSink]) {
        self.sinks = sinks
    }

    func streamStarted(sampleRate: Double) { sinks.forEach { $0.streamStarted(sampleRate: sampleRate) } }
    func write(_ samples: [Int16]) { sinks.forEach { $0.write(samples) } }
    func streamStopped() { sinks.forEach { $0.streamStopped() } }
    func streamAborted() { sinks.forEach { $0.streamAborted() } }
}
