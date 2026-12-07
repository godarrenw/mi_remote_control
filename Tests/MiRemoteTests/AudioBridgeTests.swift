import AudioToolbox
import Dispatch
import Testing
@testable import MiRemote

struct AudioBridgeTests {
    private final class Playback: AudioPlaybackOutput {
        let ring: AudioPlaybackRingBuffer
        var running: Bool? = true
        var stopStatus: OSStatus = noErr
        var stopRequests = 0
        var disposals = 0

        init(ring: AudioPlaybackRingBuffer) { self.ring = ring }

        func stopAfterPlayback() -> OSStatus {
            stopRequests += 1
            return stopStatus
        }

        func isRunning() -> Bool? { running }
        func dispose() { disposals += 1 }

        func submit(count: Int = 4, enqueue: () -> Void = {}) -> [Float]? {
            var samples = [Float](repeating: -1, count: count)
            var submitted = false
            samples.withUnsafeMutableBufferPointer {
                ring.submit(into: $0.baseAddress!, count: count) {
                    submitted = true
                    enqueue()
                }
            }
            return submitted ? samples : nil
        }
    }

    private final class Driver {
        enum StartError: Error { case unavailable }

        let stateQueue = DispatchQueue(label: "AudioBridgeTests")
        var clock = DispatchTime.now()
        var pendingChecks: [@Sendable () -> Void] = []
        var outputs: [Playback] = []
        var failToStart = false

        func makeBridge() -> AudioBridge {
            AudioBridge(stateQueue: stateQueue, scheduleDrainCheck: { [self] in pendingChecks.append($0) },
                        now: { [self] in clock }, makeOutput: { [self] _, ring in
                if failToStart { throw StartError.unavailable }
                let output = Playback(ring: ring)
                outputs.append(output)
                return output
            })
        }

        func flushEvents() { stateQueue.sync {} }

        func advance(by duration: DispatchTimeInterval = .milliseconds(20)) {
            stateQueue.sync {
                clock = clock + duration
                let checks = pendingChecks
                pendingChecks.removeAll()
                checks.forEach { $0() }
            }
        }
    }

    @Test func emptySessionDisposesWithoutWaiting() throws {
        let driver = Driver()
        let bridge = driver.makeBridge()
        bridge.streamStarted(sampleRate: 16000)
        bridge.streamStopped()
        driver.flushEvents()

        let output = try #require(driver.outputs.first)
        #expect(output.stopRequests == 0)
        #expect(output.disposals == 1)
        #expect(driver.pendingChecks.isEmpty)
    }

    @Test(arguments: [384_001.0, 2e18, Double.greatestFiniteMagnitude])
    func rejectsOversizedSampleRatesAndAllowsAValidStart(sampleRate: Double) throws {
        let driver = Driver()
        let bridge = driver.makeBridge()
        bridge.streamStarted(sampleRate: sampleRate)
        bridge.write([16384])
        driver.flushEvents()

        #expect(driver.outputs.isEmpty)
        #expect(driver.pendingChecks.isEmpty)

        bridge.streamStarted(sampleRate: 384_000)
        bridge.write([-8192])
        driver.flushEvents()

        let output = try #require(driver.outputs.first)
        #expect(output.submit() == [-0.25, 0, 0, 0])
        bridge.streamStopped()
        driver.flushEvents()
        #expect(output.stopRequests == 1)
        output.running = false
        driver.advance()
        #expect(output.disposals == 1)
        #expect(driver.pendingChecks.isEmpty)
    }

    @Test func waitsForCoreAudioEvenAfterMoreThan160Milliseconds() throws {
        let driver = Driver()
        let bridge = driver.makeBridge()
        bridge.streamStarted(sampleRate: 16000)
        bridge.write([16384, -8192])
        bridge.streamStopped()
        driver.flushEvents()

        let output = try #require(driver.outputs.first)
        #expect(output.stopRequests == 0)
        #expect(output.submit() == [0.5, -0.25, 0, 0])
        driver.advance()
        #expect(output.stopRequests == 1)
        #expect(output.submit() == nil)

        for _ in 0..<15 { driver.advance() }
        #expect(output.disposals == 0)
        output.running = false
        driver.advance()
        #expect(output.disposals == 1)
        #expect(driver.pendingChecks.isEmpty)
    }

    @Test func waitsForFinalSubmissionBeforeRequestingStop() throws {
        let driver = Driver()
        let bridge = driver.makeBridge()
        bridge.streamStarted(sampleRate: 16000)
        bridge.write([16384])
        bridge.streamStopped()
        driver.flushEvents()

        let output = try #require(driver.outputs.first)
        let samples = output.submit {
            driver.advance()
            #expect(output.stopRequests == 0)
        }
        #expect(samples == [0.5, 0, 0, 0])
        driver.advance()
        #expect(output.stopRequests == 1)
        output.running = false
        driver.advance()
        #expect(output.disposals == 1)
    }

    @Test func zeroFrameReopenReusesQueueAndPreservesThePreviousTail() throws {
        let driver = Driver()
        let bridge = driver.makeBridge()
        bridge.streamStarted(sampleRate: 16000)
        bridge.write([16384, -8192])
        bridge.streamStopped()
        bridge.streamStarted(sampleRate: 16000)
        bridge.streamStopped()
        driver.flushEvents()

        let output = try #require(driver.outputs.first)
        #expect(driver.outputs.count == 1)
        #expect(output.stopRequests == 0)
        #expect(output.disposals == 0)
        #expect(output.submit() == [0.5, -0.25, 0, 0])
        driver.advance()
        #expect(output.stopRequests == 1)
        #expect(output.disposals == 0)
        output.running = false
        driver.advance()
        #expect(output.disposals == 1)
    }

    @Test func pendingDrainDoesNotStopTheOutputReusedByAnActiveSession() throws {
        let driver = Driver()
        let bridge = driver.makeBridge()
        bridge.streamStarted(sampleRate: 16000)
        bridge.write([16384])
        bridge.streamStopped()
        driver.flushEvents()

        let output = try #require(driver.outputs.first)
        #expect(output.submit() == [0.5, 0, 0, 0])
        try #require(driver.pendingChecks.count == 1)

        bridge.streamStarted(sampleRate: 16000)
        driver.advance()
        #expect(driver.outputs.count == 1)
        #expect(output.stopRequests == 0)
        #expect(output.disposals == 0)
        #expect(driver.pendingChecks.isEmpty)

        bridge.write([-8192])
        bridge.streamStopped()
        driver.flushEvents()
        #expect(output.submit() == [-0.25, 0, 0, 0])
        driver.advance()
        #expect(output.stopRequests == 1)
        #expect(output.disposals == 0)
        output.running = false
        driver.advance()
        #expect(output.disposals == 1)
        #expect(driver.pendingChecks.isEmpty)
    }

    @Test func zeroFrameReopenDuringCoreAudioStopDoesNotDisposeOrRestartQueueEarly() throws {
        let driver = Driver()
        let bridge = driver.makeBridge()
        bridge.streamStarted(sampleRate: 16000)
        bridge.write([16384])
        driver.flushEvents()
        let output = try #require(driver.outputs.first)
        #expect(output.submit() == [0.5, 0, 0, 0])

        bridge.streamStopped()
        bridge.streamStarted(sampleRate: 16000)
        bridge.streamStopped()
        driver.flushEvents()
        driver.advance()

        #expect(driver.outputs.count == 1)
        #expect(output.stopRequests == 1)
        #expect(output.disposals == 0)
        output.running = false
        driver.advance()
        #expect(output.disposals == 1)
        #expect(driver.outputs.count == 1)
    }

    @Test func newFramesDuringCoreAudioStopPlayAfterPreviousQueueFinishes() throws {
        let driver = Driver()
        let bridge = driver.makeBridge()
        bridge.streamStarted(sampleRate: 16000)
        bridge.write([16384])
        driver.flushEvents()
        let first = try #require(driver.outputs.first)
        #expect(first.submit() == [0.5, 0, 0, 0])

        bridge.streamStopped()
        bridge.streamStarted(sampleRate: 16000)
        bridge.write([-8192])
        bridge.streamStopped()
        driver.flushEvents()
        #expect(first.submit() == nil)
        #expect(driver.outputs.count == 1)

        first.running = false
        driver.advance()
        #expect(first.disposals == 1)
        #expect(driver.outputs.count == 2)
        let second = try #require(driver.outputs.last)
        #expect(second.submit() == [-0.25, 0, 0, 0])
        driver.advance()
        #expect(second.stopRequests == 1)
        second.running = false
        driver.advance()
        #expect(second.disposals == 1)
    }

    @Test(arguments: [16_000, 48_000])
    func preservesReopenedSessionThroughTheStopTimeout(sampleRate: Int) throws {
        let driver = Driver()
        let bridge = driver.makeBridge()
        bridge.streamStarted(sampleRate: Double(sampleRate))
        bridge.write([16384])
        driver.flushEvents()
        let first = try #require(driver.outputs.first)
        #expect(first.submit() == [0.5, 0, 0, 0])

        bridge.streamStopped()
        bridge.streamStarted(sampleRate: Double(sampleRate))
        let framesPerBatch = sampleRate / 50  // 20 ms
        let batchCount = 5 * 50
        var opening = [Int16](repeating: 4096, count: framesPerBatch)
        opening[0] = 16384
        bridge.write(opening)
        let middle = [Int16](repeating: 4096, count: framesPerBatch)
        for _ in 1..<(batchCount - 1) {
            driver.advance()
            bridge.write(middle)
        }
        driver.advance()
        var closing = middle
        closing[framesPerBatch - 1] = -8192
        bridge.write(closing)
        driver.flushEvents()
        #expect(first.stopRequests == 1)
        #expect(first.disposals == 0)

        driver.advance()
        #expect(first.disposals == 1)
        #expect(driver.outputs.count == 2)
        let second = try #require(driver.outputs.last)
        let played = try #require(second.submit(count: sampleRate * 5))
        #expect(played.first == 0.5)
        #expect(played.dropFirst().dropLast().allSatisfy { $0 == 0.125 })
        #expect(played.last == -0.25)

        bridge.streamStopped()
        driver.flushEvents()
        #expect(second.stopRequests == 1)
        second.running = false
        driver.advance()
        #expect(second.disposals == 1)
        #expect(driver.pendingChecks.isEmpty)
    }

    @Test(arguments: [true, nil] as [Bool?])
    func stalledOrUnavailableRunningStatusTimesOut(running: Bool?) throws {
        let driver = Driver()
        let bridge = driver.makeBridge()
        bridge.streamStarted(sampleRate: 16000)
        bridge.write([16384])
        driver.flushEvents()
        let output = try #require(driver.outputs.first)
        #expect(output.submit() == [0.5, 0, 0, 0])

        output.running = running
        bridge.streamStopped()
        driver.flushEvents()
        driver.advance(by: .seconds(4))
        #expect(output.disposals == 0)
        driver.advance(by: .seconds(1))
        #expect(output.disposals == 1)
        #expect(driver.pendingChecks.isEmpty)
    }

    @Test func missingDeviceLeavesNoPendingStopAndAllowsRetry() throws {
        let driver = Driver()
        driver.failToStart = true
        let bridge = driver.makeBridge()
        bridge.streamStarted(sampleRate: 16000)
        bridge.write([16384])
        bridge.streamStopped()
        driver.flushEvents()
        #expect(driver.outputs.isEmpty)
        #expect(driver.pendingChecks.isEmpty)

        driver.failToStart = false
        bridge.streamStarted(sampleRate: 16000)
        bridge.streamStopped()
        driver.flushEvents()
        let output = try #require(driver.outputs.first)
        #expect(output.stopRequests == 0)
        #expect(output.disposals == 1)
    }

    @Test func missingRenderCallbacksTimeOutAndClearUnplayedSamples() throws {
        let driver = Driver()
        let bridge = driver.makeBridge()
        bridge.streamStarted(sampleRate: 16000)
        bridge.write([16384])
        bridge.streamStopped()
        driver.flushEvents()
        let first = try #require(driver.outputs.first)
        driver.advance(by: .seconds(5))
        #expect(first.stopRequests == 0)
        #expect(first.disposals == 1)

        bridge.streamStarted(sampleRate: 16000)
        bridge.streamStopped()
        driver.flushEvents()
        let second = try #require(driver.outputs.last)
        #expect(driver.outputs.count == 2)
        #expect(second.stopRequests == 0)
        #expect(second.disposals == 1)
    }

    @Test func failedStopRequestDisposesQueue() throws {
        let driver = Driver()
        let bridge = driver.makeBridge()
        bridge.streamStarted(sampleRate: 16000)
        bridge.write([16384])
        driver.flushEvents()
        let output = try #require(driver.outputs.first)
        #expect(output.submit() == [0.5, 0, 0, 0])

        output.stopStatus = -1
        bridge.streamStopped()
        driver.flushEvents()
        #expect(output.stopRequests == 1)
        #expect(output.disposals == 1)
        #expect(driver.pendingChecks.isEmpty)
    }
}
