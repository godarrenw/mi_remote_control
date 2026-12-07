import Testing
@testable import MiRemote

struct AudioBridgeTests {
    private func readBuffer(_ ring: AudioPlaybackRingBuffer, count: Int) -> (read: Int, samples: [Float]) {
        var output = [Float](repeating: -1, count: count)
        let read = output.withUnsafeMutableBufferPointer { ptr in
            ring.read(into: ptr.baseAddress!, count: count)
        }
        return (read, output)
    }

    @Test func emptyRingBufferIsImmediatelyDrained() {
        let ring = AudioPlaybackRingBuffer(capacity: 64)
        #expect(ring.isDrained(requiredSilentReads: AudioBridge.drainSilentBufferCount))
        _ = readBuffer(ring, count: 8)
        #expect(ring.isDrained(requiredSilentReads: AudioBridge.drainSilentBufferCount))
    }

    @Test func waitsForPreEnqueuedBuffersAfterRingEmpties() {
        let ring = AudioPlaybackRingBuffer(capacity: 64)
        let threshold = AudioBridge.drainSilentBufferCount
        ring.write([0.5, -0.5, 0.25])

        // Reading out the last audio samples still leaves queued AudioQueue buffers in flight.
        let first = readBuffer(ring, count: 8)
        #expect(first.read == 3)
        #expect(first.samples.prefix(3) == [0.5, -0.5, 0.25])
        #expect(first.samples.dropFirst(3).allSatisfy { $0 == 0 })
        #expect(ring.count == 0)
        #expect(!ring.isDrained(requiredSilentReads: threshold))

        for _ in 0..<(threshold - 1) {
            let silent = readBuffer(ring, count: 8)
            #expect(silent.read == 0)
            #expect(!ring.isDrained(requiredSilentReads: threshold))
        }

        let finalSilent = readBuffer(ring, count: 8)
        #expect(finalSilent.read == 0)
        #expect(ring.isDrained(requiredSilentReads: threshold))
    }

    @Test func writingNewAudioResetsDrainCounter() {
        let ring = AudioPlaybackRingBuffer(capacity: 64)
        let threshold = AudioBridge.drainSilentBufferCount
        ring.write([0.2])
        _ = readBuffer(ring, count: 4)
        for _ in 0..<(threshold - 1) {
            _ = readBuffer(ring, count: 4)
        }
        #expect(!ring.isDrained(requiredSilentReads: threshold))

        ring.write([0.8])
        #expect(!ring.isDrained(requiredSilentReads: threshold))
        _ = readBuffer(ring, count: 4)
        #expect(!ring.isDrained(requiredSilentReads: threshold))

        for _ in 0..<threshold {
            _ = readBuffer(ring, count: 4)
        }
        #expect(ring.isDrained(requiredSilentReads: threshold))
    }

    @Test func clearResetsBufferedAudioAndDrainState() {
        let ring = AudioPlaybackRingBuffer(capacity: 64)
        ring.write([0.1, 0.2, 0.3])
        _ = readBuffer(ring, count: 2)
        #expect(ring.count == 1)
        #expect(!ring.isDrained(requiredSilentReads: 1))

        ring.clear()
        #expect(ring.count == 0)
        #expect(ring.isDrained(requiredSilentReads: AudioBridge.drainSilentBufferCount))
    }
}
