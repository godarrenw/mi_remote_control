import Dispatch
import Testing
@testable import MiRemote

private let tapA = VoiceTriggerConfig(keyName: "f13", mode: .tap, imeBundlePrefix: nil)
private let tapB = VoiceTriggerConfig(keyName: "fn", mode: .tap, imeBundlePrefix: nil)
private let appA = VoiceTriggerContext(processID: 101, config: tapA)
private let appB = VoiceTriggerContext(processID: 202, config: tapB)

private final class VoiceSessionHarness: PCMSink {
    var context = appA
    var timeNs: UInt64 = 0
    var route = DefaultInputSelection()
    var device: UInt32 = 1
    var inputChanges: [UInt32] = []
    var presses: [VoiceTriggerConfig] = []
    var releases: [Bool] = []
    var cancellations = 0
    var shutdowns = 0
    var scheduled: [(DispatchTimeInterval, DispatchWorkItem)] = []
    var pcmStops = 0

    func streamStarted(sampleRate: Double) {}
    func write(_ samples: [Int16]) {}
    func streamStopped() { pcmStops += 1 }

    func makeBridge(switchInput: Bool = true) -> VoiceBridgeApp {
        let voice = VoiceBridgeApp(
            outputName: nil, wavPath: nil, gainDB: 0, verbose: false,
            switchInput: switchInput, doubao: true, sinkOverride: self,
            io: VoiceBridgeApp.VoiceIO(
                engageMic: { [unowned self] _ in route.engage(target: 2, current: device, set: setDevice) },
                restoreMic: { [unowned self] in route.restore(current: device, set: setDevice) },
                begin: { [unowned self] context, _ in presses.append(context.config) },
                end: { [unowned self] in releases.append($0) },
                cancel: { [unowned self] in cancellations += 1 },
                shutdown: { [unowned self] in shutdowns += 1 }
            ),
            schedule: { [unowned self] in scheduled.append(($0, $1)) },
            nowNs: { [unowned self] in timeNs }
        )
        voice.resolveTriggerContext = { [unowned self] in context }
        return voice
    }

    private func setDevice(_ value: UInt32) -> Bool {
        device = value
        inputChanges.append(value)
        return true
    }

    func press(_ voice: VoiceBridgeApp, release: Bool = true) {
        timeNs += 1_000_000_000
        voice.queue.sync {
            voice.atvvVoiceStarted()
            voice.atvvAudioFrame(.init([0]), sync: nil)
            if release { voice.atvvVoiceStopped() }
        }
    }

    func run(_ deadline: DispatchTimeInterval, on voice: VoiceBridgeApp) {
        let due = scheduled.filter { $0.0 == deadline }
        scheduled.removeAll { $0.0 == deadline }
        voice.queue.sync {
            for (_, work) in due where !work.isCancelled { work.perform() }
        }
    }
}

struct VoiceSessionTests {
    @Test func tapRetainsDefaultInputAfterReleaseAndRestoresAfterSecondPress() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()

        harness.press(voice)
        harness.run(.milliseconds(1_200), on: voice)
        #expect(harness.inputChanges == [2])
        #expect(harness.presses == [tapA])
        #expect(harness.releases == [true])
        #expect(harness.pcmStops == 1)

        // Cleanup must also work if the second physical press never sends STOP.
        harness.press(voice, release: false)
        #expect(harness.presses == [tapA, tapA])
        #expect(harness.releases == [true, false])
        #expect(harness.device == 2)
        harness.run(.milliseconds(1_200), on: voice)
        #expect(harness.inputChanges == [2, 1])
        harness.run(.seconds(TapVoiceSession.timeoutSeconds), on: voice)
        #expect(harness.cancellations == 0)
    }

    @Test func crossAppPressEmitsNothingAndReturnUsesOriginalKey() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()

        harness.press(voice)
        harness.context = appB
        harness.press(voice)
        #expect(harness.presses == [tapA])
        #expect(harness.inputChanges == [2])
        #expect(harness.device == 2)

        // A rule edit in the original process does not change the closing shortcut.
        harness.context = VoiceTriggerContext(processID: appA.processID, config: tapB)
        harness.press(voice)
        #expect(harness.presses == [tapA, tapA])

        harness.context = appB
        harness.press(voice)
        #expect(harness.presses == [tapA, tapA, tapB])
        harness.run(.milliseconds(1_200), on: voice)
        #expect(harness.device == 2)
    }

    @Test func manualMicrophoneSelectionSurvivesTapStop() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.press(voice)
        harness.device = 3
        harness.press(voice)
        harness.run(.milliseconds(1_200), on: voice)
        #expect(harness.inputChanges == [2])
        #expect(harness.device == 3)
    }

    @Test(arguments: ["disconnect", "shutdown", "timeout", "mode"])
    func interruptedTapClearsRoutingWithoutTogglingTheTool(_ boundary: String) {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.press(voice, release: boundary != "timeout")
        switch boundary {
        case "disconnect": voice.queue.sync { voice.atvvDisconnected(error: nil) }
        case "shutdown": voice.forceEndSessionIfActive()
        case "timeout": harness.run(.seconds(TapVoiceSession.timeoutSeconds), on: voice)
        default: voice.configureVoiceMode(routeRemoteAudio: false, switchInput: false, doubao: true)
        }
        #expect(harness.presses == [tapA])
        #expect(harness.inputChanges == [2, 1])
        #expect(harness.cancellations == 1)

        harness.context = appB
        harness.press(voice)
        #expect(harness.presses == [tapA, tapB])
    }

    @Test func macMicTapNeverChangesDefaultInput() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        voice.configureVoiceMode(routeRemoteAudio: false, switchInput: false, doubao: true)
        harness.press(voice)
        harness.press(voice)
        harness.run(.milliseconds(1_200), on: voice)
        #expect(harness.presses == [tapA, tapA])
        #expect(harness.inputChanges.isEmpty)
        #expect(harness.pcmStops == 0)
    }

    @Test(arguments: [VoiceTriggerConfig.Mode.hold, .double])
    func nonToggleModeRestoresAfterRelease(_ mode: VoiceTriggerConfig.Mode) {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        let config = VoiceTriggerConfig(keyName: "f13", mode: mode, imeBundlePrefix: nil)
        harness.context = VoiceTriggerContext(processID: appA.processID, config: config)
        harness.press(voice)
        #expect(harness.presses == [config])
        #expect(harness.releases == [false])
        #expect(harness.inputChanges == [2])
        harness.run(.milliseconds(1_200), on: voice)
        #expect(harness.inputChanges == [2, 1])
    }

    @Test func emptyPressDuringRestoreGraceDoesNotCancelRestore() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.press(voice)
        harness.press(voice)
        voice.queue.sync {
            voice.atvvVoiceStarted()
            voice.atvvVoiceStopped()
        }
        harness.run(.milliseconds(1_200), on: voice)
        #expect(harness.presses == [tapA, tapA])
        #expect(harness.inputChanges == [2, 1])
    }

    @Test func tapDebouncePreservesLatch() {
        var tap = TapVoiceSession()
        #expect(tap.press(appA, nowNs: 0) == .startTap(tapA))
        #expect(tap.press(appA, nowNs: 249_000_000) == .ignored)
        #expect(tap.isOpen)
        #expect(tap.press(appA, nowNs: 250_000_000) == .stopTap(tapA))
        #expect(tap.press(appA, nowNs: 300_000_000) == .ignored)
        #expect(!tap.isOpen)
    }

    @Test func preselectedVirtualInputIsLeftInPlace() {
        let harness = VoiceSessionHarness()
        harness.device = 2
        let voice = harness.makeBridge()
        harness.press(voice)
        harness.press(voice)
        harness.run(.milliseconds(1_200), on: voice)
        #expect(harness.inputChanges.isEmpty)
        #expect(harness.device == 2)
    }
}
