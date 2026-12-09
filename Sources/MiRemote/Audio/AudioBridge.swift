import Foundation
import CoreAudio
import AudioToolbox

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
    private var readIndex = 0
    private var writeIndex = 0
    private var fillCount = 0
    private var hadAudio = false
    private var rendering = false
    private var submissionsInProgress = 0
    private let lock = NSLock()

    init(capacity: Int) {
        self.storage = [Float](repeating: 0, count: capacity)
    }

    /// 写入样本，缓冲满则丢弃最旧的（保证实时性，宁可丢老数据不阻塞）。
    func write(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        hadAudio = true
        let capacity = storage.count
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

    func beginRendering() {
        lock.withLock { rendering = true }
    }

    func submit(into destination: UnsafeMutablePointer<Float>, count: Int, enqueue: () -> Void) {
        let shouldEnqueue = lock.withLock {
            guard rendering else { return false }
            let available = min(count, fillCount)
            let capacity = storage.count
            for index in 0..<available {
                destination[index] = storage[readIndex]
                readIndex = (readIndex + 1) % capacity
            }
            fillCount -= available
            for index in available..<count { destination[index] = 0 }
            submissionsInProgress += 1
            return true
        }
        guard shouldEnqueue else { return }
        // AudioQueue API 在锁外调用，但停机必须等最后一次提交返回。
        defer { lock.withLock { submissionsInProgress -= 1 } }
        enqueue()
    }

    enum StopPreparation {
        case waitingForSamples, noAudio, ready
    }

    func prepareToStop() -> StopPreparation {
        lock.withLock {
            guard hadAudio else {
                rendering = false
                return .noAudio
            }
            guard fillCount == 0, submissionsInProgress == 0 else { return .waitingForSamples }
            rendering = false
            hadAudio = false
            return .ready
        }
    }

    var hasSamples: Bool {
        lock.withLock { fillCount > 0 }
    }

    func clear(capacity: Int? = nil) {
        lock.withLock {
            rendering = false
            readIndex = 0
            writeIndex = 0
            fillCount = 0
            hadAudio = false
            if let capacity, capacity != storage.count {
                storage = [Float](repeating: 0, count: capacity)
            }
        }
    }
}

// MARK: - AudioBridge

protocol AudioPlaybackOutput {
    func stopAfterPlayback() -> OSStatus
    func isRunning() -> Bool?
    func dispose()
}

/// 把 16kHz Int16 单声道 PCM 实时播放到指定输出设备。
///
/// 会话及队列操作都在 stateQueue 上执行，音频回调只访问加锁的 ring。
final class AudioBridge: PCMSink, @unchecked Sendable {
    private static let defaultSampleRate = 16_000.0
    // 在计算样本数前限制输入采样率，也限制环形缓冲的最大分配量。
    private static let maximumSampleRate = 384_000.0
    private static let drainTimeoutSeconds = 5
    private static let drainTimeout = DispatchTimeInterval.seconds(drainTimeoutSeconds)
    private let stateQueue: DispatchQueue
    private let scheduleDrainCheck: (@escaping @Sendable () -> Void) -> Void
    private let now: () -> DispatchTime
    private let makeOutput: (Double, AudioPlaybackRingBuffer) throws -> AudioPlaybackOutput
    private let ring = AudioPlaybackRingBuffer(capacity: ringCapacity(sampleRate: defaultSampleRate))
    private var output: AudioPlaybackOutput?
    private var sourceSampleRate = defaultSampleRate
    private var sessionActive = false
    private var stopRequested = false
    private var drainGeneration = 0

    /// - Parameter deviceName: 目标输出设备名前缀（如 "BlackHole 2ch"）；nil = 系统默认输出。
    convenience init(deviceName: String?) {
        let stateQueue = DispatchQueue(label: "com.miremote.audiobridge.state")
        self.init(stateQueue: stateQueue, scheduleDrainCheck: { check in
            stateQueue.asyncAfter(deadline: .now() + .milliseconds(20), execute: check)
        }, now: DispatchTime.now, makeOutput: { sampleRate, ring in
            try CoreAudioPlayback(deviceName: deviceName, sampleRate: sampleRate, ring: ring)
        })
    }

    init(stateQueue: DispatchQueue,
         scheduleDrainCheck: @escaping (@escaping @Sendable () -> Void) -> Void,
         now: @escaping () -> DispatchTime,
         makeOutput: @escaping (Double, AudioPlaybackRingBuffer) throws -> AudioPlaybackOutput) {
        self.stateQueue = stateQueue
        self.scheduleDrainCheck = scheduleDrainCheck
        self.now = now
        self.makeOutput = makeOutput
    }

    deinit { output?.dispose() }

    func streamStarted(sampleRate: Double) {
        stateQueue.async { [self] in
            guard !sessionActive else { return }
            let effectiveRate = sampleRate.isFinite && sampleRate > 0 ? sampleRate : Self.defaultSampleRate
            guard effectiveRate <= Self.maximumSampleRate else {
                NSLog("[AudioBridge] 启动失败: 采样率 \(effectiveRate) Hz 超过上限 \(Self.maximumSampleRate) Hz")
                return
            }
            sessionActive = true
            if sourceSampleRate != effectiveRate {
                if !stopRequested { disposeOutput() }
                ring.clear(capacity: Self.ringCapacity(sampleRate: effectiveRate))
                sourceSampleRate = effectiveRate
            }
            // 同采样率重开时保留尾音。若 Core Audio 已开始停机，新帧先留在 ring。
            if output == nil { startOutput() }
        }
    }

    func write(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        let floats = samples.map { Float($0) / 32768.0 }
        stateQueue.async { [self] in
            guard sessionActive, output != nil else { return }
            ring.write(floats)
        }
    }

    func streamStopped() {
        stateQueue.async { [self] in
            guard sessionActive else { return }
            sessionActive = false
            if !stopRequested { drainSamples() }
        }
    }

    private static func ringCapacity(sampleRate: Double) -> Int {
        // 停机时旧队列不再读取。预留完整的等待窗口，再留一秒容纳轮询抖动和批量到帧。
        // 超过容量时沿用 ring 的覆盖策略，保留最新的样本。
        Int((sampleRate * Double(drainTimeoutSeconds + 1)).rounded(.up))
    }

    private func startOutput() {
        ring.beginRendering()
        do {
            output = try makeOutput(sourceSampleRate, ring)
        } catch {
            ring.clear()
            NSLog("[AudioBridge] 启动失败: \(error)")
        }
    }

    private func drainSamples() {
        guard output != nil else { return }
        drainGeneration += 1
        checkBufferedSamples(generation: drainGeneration, deadline: now() + Self.drainTimeout)
    }

    private func checkBufferedSamples(generation: Int, deadline: DispatchTime) {
        guard generation == drainGeneration, !sessionActive, !stopRequested, let output else { return }
        switch ring.prepareToStop() {
        case .noAudio:
            disposeOutput()
        case .ready:
            stopRequested = true
            let status = output.stopAfterPlayback()
            if status == noErr {
                let playbackDeadline = now() + Self.drainTimeout
                scheduleDrainCheck { [self] in
                    checkPlaybackStopped(deadline: playbackDeadline)
                }
            } else {
                NSLog("[AudioBridge] 异步停止播放失败: \(status)")
                finishPlayback()
            }
        case .waitingForSamples:
            if now() >= deadline {
                NSLog("[AudioBridge] 等待提交尾音超时")
                disposeOutput()
                ring.clear()
            } else {
                scheduleDrainCheck { [self] in
                    checkBufferedSamples(generation: generation, deadline: deadline)
                }
            }
        }
    }

    private func checkPlaybackStopped(deadline: DispatchTime) {
        guard stopRequested, let output else { return }
        if output.isRunning() == false {
            finishPlayback()
        } else if now() >= deadline {
            NSLog("[AudioBridge] 等待播放队列停止超时")
            finishPlayback()
        } else {
            scheduleDrainCheck { [self] in checkPlaybackStopped(deadline: deadline) }
        }
    }

    private func finishPlayback() {
        disposeOutput()
        stopRequested = false
        if sessionActive || ring.hasSamples {
            startOutput()
            if !sessionActive { drainSamples() }
        }
    }

    private func disposeOutput() {
        output?.dispose()
        output = nil
    }

    /// 枚举所有输出设备名（给 CLI --list-audio-devices 用）。
    static func listOutputDevices() -> [String] {
        CoreAudioDevices.outputDeviceNames()
    }
}

// MARK: - 固定设备的播放队列

private struct CoreAudioPlayback: AudioPlaybackOutput {
    private static let queueBufferCount = 3
    private static let queueBufferDurationSeconds = 0.02
    private let queue: AudioQueueRef

    init(deviceName: String?, sampleRate: Double, ring: AudioPlaybackRingBuffer) throws {
        // AVAudioEngine 的 I/O 节点会跟随默认设备重配置，直接修改其底层 AUHAL
        // 无法保持显式输出绑定。AudioQueue 直接绑定设备 UID，与默认输入切换独立。
        var format = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0
        )
        var created: AudioQueueRef?
        try Self.check(AudioQueueNewOutput(&format, { context, queue, buffer in
            guard let context else { return }
            let ring = Unmanaged<AudioPlaybackRingBuffer>.fromOpaque(context).takeUnretainedValue()
            let count = Int(buffer.pointee.mAudioDataBytesCapacity) / MemoryLayout<Float>.size
            ring.submit(into: buffer.pointee.mAudioData.assumingMemoryBound(to: Float.self), count: count) {
                buffer.pointee.mAudioDataByteSize = buffer.pointee.mAudioDataBytesCapacity
                AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
            }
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
                try Self.check(uidStatus, "读取输出设备 UID")
                guard let uid = maybeUID else {
                    throw NSError(domain: "AudioBridge", code: -4,
                                  userInfo: [NSLocalizedDescriptionKey: "输出设备 UID 为空"])
                }
                var unmanagedUID: Unmanaged<CFString>? = Unmanaged.passUnretained(uid)
                try withExtendedLifetime(uid) {
                    try withUnsafePointer(to: &unmanagedUID) { pointer in
                        try Self.check(AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice,
                                                        pointer, UInt32(MemoryLayout<Unmanaged<CFString>?>.size)), "绑定输出设备")
                    }
                }
            }
            // 3 个 20ms 单声道缓冲；AudioQueue 负责向设备采样率/通道格式转换。
            let byteCount = UInt32(sampleRate * Self.queueBufferDurationSeconds) * UInt32(MemoryLayout<Float>.size)
            for _ in 0..<Self.queueBufferCount {
                var allocated: AudioQueueBufferRef?
                try Self.check(AudioQueueAllocateBuffer(queue, byteCount, &allocated), "分配播放缓冲")
                guard let buffer = allocated else {
                    throw NSError(domain: "AudioBridge", code: -2,
                                  userInfo: [NSLocalizedDescriptionKey: "未分配播放缓冲"])
                }
                memset(buffer.pointee.mAudioData, 0, Int(byteCount))
                buffer.pointee.mAudioDataByteSize = byteCount
                try Self.check(AudioQueueEnqueueBuffer(queue, buffer, 0, nil), "提交播放缓冲")
            }
            try Self.check(AudioQueueStart(queue, nil), "启动播放")
            self.queue = queue
        } catch {
            AudioQueueDispose(queue, true)
            throw error
        }
    }

    func stopAfterPlayback() -> OSStatus {
        AudioQueueStop(queue, false)
    }

    func isRunning() -> Bool? {
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioQueueGetProperty(queue, kAudioQueueProperty_IsRunning, &running, &size) == noErr
        else { return nil }
        return running != 0
    }

    func dispose() {
        // 同步销毁以保证回调退出后才释放其使用的 ring。
        AudioQueueDispose(queue, true)
    }

    private static func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else {
            throw NSError(domain: "AudioBridge", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "\(operation)失败 (\(status))"])
        }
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
    static func writeWAV(samples: [Int16], sampleRate: Double, to url: URL) throws {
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

/// 按次归档每段遥控器语音（用于事后复盘录音与决策链路）。
final class SessionWAVArchiveSink: PCMSink {
    private let directory: URL
    private let ioQueue = DispatchQueue(label: "com.miremote.wav-archive", qos: .utility)
    private let lock = NSLock()
    private var sampleRate: Double = 16000
    private var samples: [Int16] = []
    private(set) var lastSavedURL: URL?
    nonisolated(unsafe) static var latestSavedPath: String?

    static func defaultDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MiRemote", isDirectory: true)
            .appendingPathComponent("jev_recordings", isDirectory: true)
    }

    init(directory: URL = SessionWAVArchiveSink.defaultDirectory()) {
        self.directory = directory
    }

    func streamStarted(sampleRate: Double) {
        lock.withLock {
            self.sampleRate = sampleRate
            samples.removeAll(keepingCapacity: true)
        }
    }

    func write(_ samples: [Int16]) {
        lock.withLock { self.samples.append(contentsOf: samples) }
    }

    func streamStopped() {
        let (snapshot, sr): ([Int16], Double) = lock.withLock {
            let s = samples
            samples.removeAll(keepingCapacity: true)
            return (s, sampleRate)
        }
        guard !snapshot.isEmpty else { return }
        let dir = directory
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let url = dir.appendingPathComponent("voice-\(fmt.string(from: Date())).wav")
        lock.withLock {
            lastSavedURL = url
            Self.latestSavedPath = url.path
        }
        ioQueue.async {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try WAVSink.writeWAV(samples: snapshot, sampleRate: sr, to: url)
            } catch {
                NSLog("[SessionWAVArchiveSink] 归档录音失败: \(error)")
            }
        }
    }

    func streamAborted() {
        lock.withLock { samples.removeAll(keepingCapacity: true) }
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
