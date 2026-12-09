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
    var device: UInt32? = 1
    var inputChanges: [UInt32] = []
    var presses: [VoiceTriggerConfig] = []
    var releases: [Bool] = []
    var cancellations = 0
    var shutdowns = 0
    var scheduled: [(DispatchTimeInterval, DispatchWorkItem)] = []
    var pcmStops = 0
    var pcmWrites = 0
    var pcmAborts = 0
    var deferBegin = false
    var pendingBegins: [(request: VoiceTriggerRequest, done: (VoiceTriggerBeginResult) -> Void)] = []
    var shutdownSleeps: [useconds_t] = []
    var restoreReadSequence: [UInt32?]?

    func streamStarted(sampleRate: Double) {}
    func write(_ samples: [Int16]) { pcmWrites += 1 }
    func streamStopped() { pcmStops += 1 }
    func streamAborted() { pcmAborts += 1 }

    func makeBridge(switchInput: Bool = true) -> VoiceBridgeApp {
        let voice = VoiceBridgeApp(
            outputName: nil, wavPath: nil, gainDB: 0, verbose: false,
            switchInput: switchInput, doubao: true, sinkOverride: self,
            io: VoiceBridgeApp.VoiceIO(
                engageMic: { [unowned self] _ in route.engage(target: 2, current: device, set: setDevice) },
                restoreMic: { [unowned self] in
                    if let seq = restoreReadSequence, !seq.isEmpty {
                        device = restoreReadSequence?.removeFirst() ?? nil
                    }
                    return route.restore(current: device, set: setDevice) != .retryNeeded
                },
                begin: { [unowned self] request, done in
                    if deferBegin {
                        pendingBegins.append((request, done))
                        return
                    }
                    guard request.isValid() else {
                        done(.rejected)
                        return
                    }
                    if request.context.config.mode == .tap && request.currentProcess() != request.context.processID {
                        done(.rejected)
                        return
                    }
                    presses.append(request.context.config)
                    done(.emitted)
                },
                end: { [unowned self] in releases.append($0) },
                cancel: { [unowned self] in cancellations += 1 },
                shutdown: { [unowned self] in shutdowns += 1 }
            ),
            schedule: { [unowned self] in scheduled.append(($0, $1)) },
            nowNs: { [unowned self] in timeNs },
            shutdownSleep: { [unowned self] in shutdownSleeps.append($0) }
        )
        voice.resolveTriggerContext = { [unowned self] in context }
        return voice
    }

    func flushNextBegin(on voice: VoiceBridgeApp, result: VoiceTriggerBeginResult? = nil) {
        guard !pendingBegins.isEmpty else { return }
        let next = pendingBegins.removeFirst()
        if let result {
            if result == .emitted {
                presses.append(next.request.context.config)
            }
            next.done(result)
            voice.queue.sync {}
            return
        }
        guard next.request.isValid() else {
            next.done(.rejected)
            voice.queue.sync {}
            return
        }
        if next.request.context.config.mode == .tap && next.request.currentProcess() != next.request.context.processID {
            next.done(.rejected)
        } else {
            presses.append(next.request.context.config)
            next.done(.emitted)
        }
        voice.queue.sync {}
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
        #expect(tap.press(appA, nowNs: 0) == .startTap(tapA, token: 1))
        #expect(tap.confirm(token: 1, result: .emitted) == .started)
        #expect(tap.press(appA, nowNs: 249_000_000) == .ignored)
        #expect(tap.isOpen)
        #expect(tap.press(appA, nowNs: 250_000_000) == .stopTap(tapA, token: 2))
        #expect(tap.press(appA, nowNs: 300_000_000) == .ignored)
        #expect(tap.confirm(token: 2, result: .emitted) == .stopped)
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

    @Test func defaultInputReadFailureRetainsRecordAndRetries() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.press(voice)
        harness.device = nil
        harness.press(voice)
        harness.run(.milliseconds(1_200), on: voice)
        #expect(harness.inputChanges == [2])
        #expect(harness.scheduled.contains { $0.0 == VoiceBridgeApp.micRestoreRetryDelay })

        harness.device = 2
        harness.run(VoiceBridgeApp.micRestoreRetryDelay, on: voice)
        #expect(harness.inputChanges == [2, 1])
        #expect(harness.device == 1)
    }

    @Test func defaultInputRetryPreservesUserSwitch() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.press(voice)
        harness.device = nil
        harness.press(voice)
        harness.run(.milliseconds(1_200), on: voice)
        harness.device = 3
        harness.run(VoiceBridgeApp.micRestoreRetryDelay, on: voice)
        #expect(harness.inputChanges == [2])
        #expect(harness.device == 3)
        #expect(!harness.scheduled.contains { $0.0 == VoiceBridgeApp.micRestoreRetryDelay })
    }

    @Test func defaultInputRetryIsBoundedAndShutdownStillRetries() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.press(voice)
        harness.device = nil
        harness.press(voice)
        harness.run(.milliseconds(1_200), on: voice)
        for _ in 0..<VoiceBridgeApp.micRestoreMaxRetries {
            #expect(harness.scheduled.contains { $0.0 == VoiceBridgeApp.micRestoreRetryDelay })
            harness.run(VoiceBridgeApp.micRestoreRetryDelay, on: voice)
        }
        #expect(!harness.scheduled.contains { $0.0 == VoiceBridgeApp.micRestoreRetryDelay })

        harness.device = 2
        voice.forceEndSessionIfActive()
        #expect(harness.inputChanges == [2, 1])
        #expect(harness.device == 1)
    }

    @Test func micRestoreDelayStartsAfterStopShortcutEmits() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.press(voice)

        harness.deferBegin = true
        harness.press(voice)
        #expect(!harness.scheduled.contains { $0.0 == .milliseconds(1_200) })

        harness.flushNextBegin(on: voice)
        #expect(harness.scheduled.contains { $0.0 == .milliseconds(1_200) })
        #expect(harness.device == 2)
        harness.run(.milliseconds(1_200), on: voice)
        #expect(harness.inputChanges == [2, 1])
    }

    @Test func modeSwitchWhileHeldAbortsTapAudioStreamAndUnblocksNextPress() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.press(voice, release: false)
        #expect(harness.pcmWrites == 1)

        voice.configureVoiceMode(routeRemoteAudio: false, switchInput: false, doubao: true)
        #expect(harness.pcmAborts == 1)
        #expect(harness.inputChanges == [2, 1])

        voice.queue.sync { voice.atvvAudioFrame(.init([0]), sync: nil) }
        #expect(harness.pcmWrites == 1)

        harness.press(voice)
        #expect(harness.presses == [tapA, tapA])
    }

    @Test func modeSwitchWhileHeldInHoldModeAbortsAudioButStillReleasesKey() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        let holdConfig = VoiceTriggerConfig(keyName: "f13", mode: .hold, imeBundlePrefix: nil)
        harness.context = VoiceTriggerContext(processID: appA.processID, config: holdConfig)

        harness.press(voice, release: false)
        #expect(harness.pcmWrites == 1)
        voice.configureVoiceMode(routeRemoteAudio: false, switchInput: false, doubao: true)
        #expect(harness.pcmAborts == 1)
        #expect(harness.inputChanges == [2, 1])

        voice.queue.sync {
            voice.atvvAudioFrame(.init([0]), sync: nil)
            voice.atvvVoiceStopped()
        }
        #expect(harness.pcmWrites == 1)
        #expect(harness.pcmStops == 0)
        #expect(harness.releases == [false])
    }

    @Test func missedStopOnSecondTapAutoClosesSessionForNextPress() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.press(voice)
        harness.press(voice, release: false)
        #expect(harness.scheduled.contains { $0.0 == VoiceBridgeApp.stopTailTimeout })

        harness.run(VoiceBridgeApp.stopTailTimeout, on: voice)
        #expect(harness.pcmAborts == 1)

        harness.press(voice)
        #expect(harness.presses == [tapA, tapA, tapA])
    }

    @Test func normalStopCancelsTailTimeoutAndDoesNotAffectNextSession() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.press(voice)
        harness.press(voice)
        harness.press(voice, release: false)

        harness.run(VoiceBridgeApp.stopTailTimeout, on: voice)
        #expect(harness.pcmAborts == 0)
        #expect(harness.presses == [tapA, tapA, tapA])
    }

    @Test func rejectedTapStartRollsBackLatchAndRestoresMic() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.deferBegin = true

        harness.press(voice)
        harness.context = appB
        harness.flushNextBegin(on: voice)

        #expect(harness.presses.isEmpty)
        #expect(harness.device == 1)
        #expect(!harness.scheduled.contains { $0.0 == .seconds(TapVoiceSession.timeoutSeconds) })

        harness.deferBegin = false
        harness.context = appA
        harness.press(voice)
        #expect(harness.presses == [tapA])
        #expect(harness.device == 2)
    }

    @Test func rejectedTapStopPreservesOpenerTimeoutAndMic() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.press(voice)

        harness.deferBegin = true
        harness.press(voice)
        harness.context = appB
        harness.flushNextBegin(on: voice)

        #expect(harness.presses == [tapA])
        #expect(harness.device == 2)
        #expect(!harness.scheduled.contains { $0.0 == .milliseconds(1_200) })
        #expect(harness.scheduled.contains { $0.0 == .seconds(TapVoiceSession.timeoutSeconds) })

        harness.deferBegin = false
        harness.context = VoiceTriggerContext(processID: appA.processID, config: tapB)
        harness.press(voice)
        harness.run(.milliseconds(1_200), on: voice)
        #expect(harness.presses == [tapA, tapA])
        #expect(harness.inputChanges == [2, 1])
    }

    @Test func staleBeginCompletionAfterCleanupIsIgnored() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.deferBegin = true

        harness.press(voice)
        let inFlight = harness.pendingBegins.removeFirst()
        voice.queue.sync { voice.atvvDisconnected(error: nil) }
        #expect(!inFlight.request.isValid())
        inFlight.done(.emitted)
        voice.queue.sync {}

        #expect(harness.releases.isEmpty)
        #expect(!harness.scheduled.contains { $0.0 == .seconds(TapVoiceSession.timeoutSeconds) })

        harness.deferBegin = false
        harness.context = appB
        harness.press(voice)
        #expect(harness.presses == [tapB])
    }

    @Test func timeoutDiscardInvalidatesPendingStopShortcutEvenWhenAppStillFrontmost() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.press(voice)

        harness.deferBegin = true
        harness.press(voice)
        harness.run(.seconds(TapVoiceSession.timeoutSeconds), on: voice)
        harness.flushNextBegin(on: voice)

        #expect(harness.presses == [tapA])
        #expect(harness.device == 1)
        #expect(harness.cancellations == 1)
    }

    @Test func modeSwitchDiscardInvalidatesPendingStartShortcutEvenWhenAppStillFrontmost() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.deferBegin = true

        harness.press(voice)
        voice.configureVoiceMode(routeRemoteAudio: false, switchInput: false, doubao: true)
        harness.flushNextBegin(on: voice)

        #expect(harness.presses.isEmpty)
        #expect(harness.device == 1)
    }

    @Test func shutdownRetriesDefaultInputReadFailureAndRestores() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.press(voice)

        harness.restoreReadSequence = [nil, nil, 2]
        let ok = voice.forceEndSessionIfActive()

        #expect(ok)
        #expect(harness.inputChanges == [2, 1])
        #expect(harness.device == 1)
        #expect(harness.shutdownSleeps.count == 2)
    }

    @Test func shutdownRetryPreservesUserSwitchWithoutOverwriting() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.press(voice)

        harness.restoreReadSequence = [nil, 3]
        let ok = voice.forceEndSessionIfActive()

        #expect(ok)
        #expect(harness.inputChanges == [2])
        #expect(harness.device == 3)
        #expect(harness.shutdownSleeps.count == 1)
    }

    @Test func shutdownReportsFailureWhenBoundedRetriesExhaust() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.press(voice)

        harness.restoreReadSequence = [nil, nil, nil, nil]
        let ok = voice.forceEndSessionIfActive()

        #expect(!ok)
        #expect(harness.inputChanges == [2])
        #expect(harness.shutdownSleeps.count == VoiceBridgeApp.shutdownMicRestoreMaxRetries)
    }

    @Test func stopTapPassesIsTapStopFlagAndStartTapDoesNot() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.deferBegin = true

        harness.press(voice)
        #expect(harness.pendingBegins.last?.request.isTapStop == false)
        harness.flushNextBegin(on: voice)

        harness.press(voice)
        #expect(harness.pendingBegins.last?.request.isTapStop == true)
        harness.flushNextBegin(on: voice)

        harness.run(.milliseconds(1_200), on: voice)
        #expect(harness.inputChanges == [2, 1])
    }

    @Test func startTapPartialFailureReleasesKeyWhenStopArrivesBeforeCompletion() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.deferBegin = true

        harness.press(voice, release: true)
        #expect(harness.releases.isEmpty)

        harness.flushNextBegin(on: voice, result: .failedWithKeyDown)
        #expect(harness.releases == [false])
        #expect(harness.device == 1)
        #expect(harness.inputChanges == [2, 1])
        #expect(!harness.scheduled.contains { $0.0 == .seconds(TapVoiceSession.timeoutSeconds) })

        harness.deferBegin = false
        harness.press(voice)
        #expect(harness.presses == [tapA])
        #expect(harness.device == 2)
    }

    @Test func startTapPartialFailureReleasesKeyOnceWhenStopArrivesAfterCompletion() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.deferBegin = true

        harness.press(voice, release: false)
        harness.flushNextBegin(on: voice, result: .failedWithKeyDown)
        #expect(harness.releases == [false])
        #expect(harness.pcmAborts == 1)
        #expect(harness.device == 1)

        voice.queue.sync { voice.atvvVoiceStopped() }
        #expect(harness.releases == [false])
        #expect(harness.presses.isEmpty)
    }

    @Test func stopTapPartialFailureReleasesKeyWhilePreservingSessionWhenStopArrivesBeforeCompletion() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.press(voice)
        #expect(harness.releases == [true])

        harness.deferBegin = true
        harness.press(voice, release: true)
        #expect(harness.releases == [true])

        harness.flushNextBegin(on: voice, result: .failedWithKeyDown)
        #expect(harness.releases == [true, true])
        #expect(harness.device == 2)
        #expect(!harness.scheduled.contains { $0.0 == .milliseconds(1_200) })
        #expect(harness.scheduled.contains { $0.0 == .seconds(TapVoiceSession.timeoutSeconds) })

        harness.deferBegin = false
        harness.context = VoiceTriggerContext(processID: appA.processID, config: tapB)
        harness.press(voice)
        harness.run(.milliseconds(1_200), on: voice)
        #expect(harness.presses == [tapA, tapA])
        #expect(harness.inputChanges == [2, 1])
    }

    @Test func stopTapPartialFailureReleasesKeyOnceWhilePreservingSessionWhenStopArrivesAfterCompletion() {
        let harness = VoiceSessionHarness()
        let voice = harness.makeBridge()
        harness.press(voice)
        #expect(harness.releases == [true])

        harness.deferBegin = true
        harness.press(voice, release: false)
        harness.flushNextBegin(on: voice, result: .failedWithKeyDown)
        #expect(harness.releases == [true, true])

        voice.queue.sync { voice.atvvVoiceStopped() }
        #expect(harness.releases == [true, true])
        #expect(harness.device == 2)
        #expect(!harness.scheduled.contains { $0.0 == .milliseconds(1_200) })

        harness.deferBegin = false
        harness.press(voice)
        harness.run(.milliseconds(1_200), on: voice)
        #expect(harness.presses == [tapA, tapA])
        #expect(harness.inputChanges == [2, 1])
    }
}
