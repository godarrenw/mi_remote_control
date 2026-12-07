import Darwin
import Testing
@testable import MiRemote

struct VoiceTriggerTests {
    private let tapCfg = VoiceTriggerConfig(keyName: "fn", mode: .tap, imeBundlePrefix: nil)
    private let tapDoubaoCfg = VoiceTriggerConfig(keyName: "fn", mode: .tap,
                                                  imeBundlePrefix: "com.bytedance.inputmethod")
    private let doubleCfg = VoiceTriggerConfig(keyName: "right_option", mode: .double,
                                               imeBundlePrefix: "com.bytedance.inputmethod")
    private let holdCfg = VoiceTriggerConfig(keyName: "right_option", mode: .hold,
                                             imeBundlePrefix: "com.bytedance.inputmethod")

    @Test func tapModeEmitsOnlyOnBeginAndRestoresIMEOnlyWhenLatchCloses() {
        var machine = VoiceTriggerStateMachine()

        #expect(machine.begin(config: tapDoubaoCfg) == .init(cleanupBeforeStart: nil, emission: .tap))
        #expect(machine.end(keepTapOpen: true) == .none)

        #expect(machine.begin(config: tapDoubaoCfg) == .init(cleanupBeforeStart: nil, emission: .tap))
        #expect(machine.end(keepTapOpen: false) == .restoreOnly)
        #expect(machine.end(keepTapOpen: false) == .none)

        #expect(machine.begin(config: tapDoubaoCfg) == .init(cleanupBeforeStart: nil, emission: .tap))
        #expect(machine.shutdown() == nil)
    }

    @Test func doubleModeCompletesStartAndSingleTapEndIncludingQuickRestart() {
        var machine = VoiceTriggerStateMachine()

        // First press starts with double-tap; duplicate begin while active is ignored; end completes with single tap.
        #expect(machine.begin(config: doubleCfg) == .init(cleanupBeforeStart: nil, emission: .doubleTap))
        #expect(machine.begin(config: doubleCfg) == .init(cleanupBeforeStart: nil, emission: .none))
        #expect(machine.end(keepTapOpen: false) == .emitAndRestore(.init(config: doubleCfg, emission: .tap)))

        // Spurious unmatched end does nothing.
        #expect(machine.end(keepTapOpen: false) == .none)

        // A new double session starts immediately after the previous one ends.
        #expect(machine.begin(config: doubleCfg) == .init(cleanupBeforeStart: nil, emission: .doubleTap))
        #expect(machine.end(keepTapOpen: false) == .emitAndRestore(.init(config: doubleCfg, emission: .tap)))

        // Shutdown mid-session closes an active double-mode recording with one tap.
        #expect(machine.begin(config: doubleCfg) == .init(cleanupBeforeStart: nil, emission: .doubleTap))
        #expect(machine.shutdown() == .init(config: doubleCfg, emission: .tap))
        #expect(machine.shutdown() == nil)
    }

    @Test func holdModeSymmetricallyReleasesOnConfigSwitchAndShutdown() {
        var machine = VoiceTriggerStateMachine()
        #expect(machine.begin(config: holdCfg) == .init(cleanupBeforeStart: nil, emission: .keyDown))
        #expect(machine.begin(config: holdCfg) == .init(cleanupBeforeStart: nil, emission: .none))
        #expect(machine.end(keepTapOpen: false) == .scheduleHoldRelease)
        #expect(machine.completeHoldRelease() == .init(config: holdCfg, emission: .keyUp))

        // Switching from active double session to tap emits cleanup tap on old config first.
        #expect(machine.begin(config: doubleCfg) == .init(cleanupBeforeStart: nil, emission: .doubleTap))
        let switchToTap = machine.begin(config: tapCfg)
        #expect(switchToTap == .init(cleanupBeforeStart: .init(config: doubleCfg, emission: .tap), emission: .tap))
        #expect(machine.end(keepTapOpen: true) == .none)

        // Switching from active hold session releases old modifier key before starting tap.
        #expect(machine.begin(config: holdCfg) == .init(cleanupBeforeStart: nil, emission: .keyDown))
        let switchHoldToTap = machine.begin(config: tapCfg)
        #expect(switchHoldToTap == .init(cleanupBeforeStart: .init(config: holdCfg, emission: .keyUp), emission: .tap))
        #expect(machine.shutdown() == nil)

        #expect(machine.begin(config: holdCfg).emission == .keyDown)
        #expect(machine.shutdown() == .init(config: holdCfg, emission: .keyUp))
        #expect(machine.shutdown() == nil)
    }

    @Test func tapModeWithoutIMESkipsRestore() {
        var machine = VoiceTriggerStateMachine()
        #expect(machine.begin(config: tapCfg) == .init(cleanupBeforeStart: nil, emission: .tap))
        #expect(machine.end(keepTapOpen: true) == .none)
        #expect(machine.begin(config: tapCfg) == .init(cleanupBeforeStart: nil, emission: .tap))
        #expect(machine.end(keepTapOpen: false) == .none)
    }

    @Test func tapVoiceSessionConfirmRollbackAndStaleTokens() {
        var tap = TapVoiceSession()
        let appA = VoiceTriggerContext(processID: 101, config: tapCfg)
        let appB = VoiceTriggerContext(processID: 202, config: tapDoubaoCfg)

        #expect(tap.press(appA, nowNs: 1_000_000_000) == .startTap(tapCfg, token: 1))
        #expect(tap.isOpen)
        #expect(tap.confirm(token: 1, emitted: false) == .startRejected)
        #expect(!tap.isOpen)
        #expect(tap.press(appA, nowNs: 1_050_000_000) == .startTap(tapCfg, token: 2))
        #expect(tap.confirm(token: 2, emitted: true) == .started)
        #expect(tap.isOpen)

        #expect(tap.press(appA, nowNs: 2_000_000_000) == .stopTap(tapCfg, token: 3))
        #expect(tap.confirm(token: 3, emitted: false) == .stopRejected)
        #expect(tap.isOpen)
        #expect(tap.press(appB, nowNs: 2_050_000_000) == .blockedByForeground)
        #expect(tap.press(VoiceTriggerContext(processID: 101, config: tapDoubaoCfg), nowNs: 2_050_000_000)
                == .stopTap(tapCfg, token: 4))

        let wasOpen = tap.reset()
        #expect(wasOpen)
        #expect(!tap.isOpen)
        #expect(tap.press(appB, nowNs: 3_000_000_000) == .startTap(tapDoubaoCfg, token: 5))
        #expect(tap.confirm(token: 4, emitted: true) == .stale)
        #expect(tap.confirm(token: 5, emitted: true) == .started)
    }

    @Test func rejectedTapStopPreservesIMEWhileRejectedTapStartRestoresIME() {
        var machine = VoiceTriggerStateMachine()
        var currentPid: pid_t? = 101
        var restoreCalls = 0
        var emitCalls = 0

        let startRequest = VoiceTriggerRequest(
            context: VoiceTriggerContext(processID: 101, config: tapDoubaoCfg),
            isTapStop: false,
            currentProcess: { currentPid }
        )
        let startOutcome = VoiceTriggerExecutor.runBegin(
            machine: &machine,
            request: startRequest,
            bumpRestoreGeneration: {},
            switchIME: { _ in currentPid = 202 },
            restoreIME: { _ in restoreCalls += 1 },
            emit: { _, _ in emitCalls += 1; return true }
        )
        #expect(startOutcome == .rejected(.foregroundMismatch, restoreIME: true))
        #expect(restoreCalls == 1)
        #expect(emitCalls == 0)

        currentPid = 101
        let stopRequest = VoiceTriggerRequest(
            context: VoiceTriggerContext(processID: 101, config: tapDoubaoCfg),
            isTapStop: true,
            currentProcess: { currentPid }
        )
        let stopOutcome = VoiceTriggerExecutor.runBegin(
            machine: &machine,
            request: stopRequest,
            bumpRestoreGeneration: {},
            switchIME: { _ in currentPid = 202 },
            restoreIME: { _ in restoreCalls += 1 },
            emit: { _, _ in emitCalls += 1; return true }
        )
        #expect(stopOutcome == .rejected(.foregroundMismatch, restoreIME: false))
        #expect(restoreCalls == 1)
        #expect(emitCalls == 0)
        #expect(machine.shutdown() == nil)
    }

    @Test func invalidatedBeginRequestSkipsEmitBeforeAndAfterIMESwitch() {
        var machine = VoiceTriggerStateMachine()
        var switchCalls = 0
        var emitCalls = 0

        let preInvalid = VoiceTriggerRequest(
            context: VoiceTriggerContext(processID: 101, config: tapDoubaoCfg),
            isTapStop: true,
            isValid: { false },
            currentProcess: { 101 }
        )
        let preOutcome = VoiceTriggerExecutor.runBegin(
            machine: &machine,
            request: preInvalid,
            bumpRestoreGeneration: {},
            switchIME: { _ in switchCalls += 1 },
            restoreIME: { _ in },
            emit: { _, _ in emitCalls += 1; return true }
        )
        #expect(preOutcome == .rejected(.invalidated, restoreIME: false))
        #expect(switchCalls == 0)
        #expect(emitCalls == 0)

        var stillValid = true
        let midInvalid = VoiceTriggerRequest(
            context: VoiceTriggerContext(processID: 101, config: tapDoubaoCfg),
            isTapStop: true,
            isValid: { stillValid },
            currentProcess: { 101 }
        )
        let midOutcome = VoiceTriggerExecutor.runBegin(
            machine: &machine,
            request: midInvalid,
            bumpRestoreGeneration: {},
            switchIME: { _ in
                switchCalls += 1
                stillValid = false
            },
            restoreIME: { _ in },
            emit: { _, _ in emitCalls += 1; return true }
        )
        #expect(midOutcome == .rejected(.invalidated, restoreIME: false))
        #expect(switchCalls == 1)
        #expect(emitCalls == 0)
        #expect(machine.shutdown() == nil)
    }

    @Test func emitFailureRejectsWithoutClaimingSuccess() {
        var machine = VoiceTriggerStateMachine()
        var restoreCalls = 0

        let startOutcome = VoiceTriggerExecutor.runBegin(
            machine: &machine,
            request: VoiceTriggerRequest(
                context: VoiceTriggerContext(processID: 101, config: tapDoubaoCfg),
                isTapStop: false,
                currentProcess: { 101 }
            ),
            bumpRestoreGeneration: {},
            switchIME: { _ in },
            restoreIME: { _ in restoreCalls += 1 },
            emit: { _, _ in false }
        )
        #expect(startOutcome == .rejected(.emitFailed, restoreIME: true))
        #expect(restoreCalls == 1)
        #expect(machine.shutdown() == nil)

        let stopOutcome = VoiceTriggerExecutor.runBegin(
            machine: &machine,
            request: VoiceTriggerRequest(
                context: VoiceTriggerContext(processID: 101, config: tapDoubaoCfg),
                isTapStop: true,
                currentProcess: { 101 }
            ),
            bumpRestoreGeneration: {},
            switchIME: { _ in },
            restoreIME: { _ in restoreCalls += 1 },
            emit: { _, _ in false }
        )
        #expect(stopOutcome == .rejected(.emitFailed, restoreIME: false))
        #expect(restoreCalls == 1)
        #expect(machine.shutdown() == nil)
    }
}
