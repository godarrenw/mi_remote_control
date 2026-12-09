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
        #expect(tap.confirm(token: 1, result: .rejected) == .startRejected(needsRelease: false))
        #expect(!tap.isOpen)
        #expect(tap.press(appA, nowNs: 1_050_000_000) == .startTap(tapCfg, token: 2))
        #expect(tap.confirm(token: 2, result: .failedWithKeyDown) == .startRejected(needsRelease: true))
        #expect(!tap.isOpen)
        #expect(tap.press(appA, nowNs: 1_100_000_000) == .startTap(tapCfg, token: 3))
        #expect(tap.confirm(token: 3, result: .emitted) == .started)
        #expect(tap.isOpen)

        #expect(tap.press(appA, nowNs: 2_000_000_000) == .stopTap(tapCfg, token: 4))
        #expect(tap.confirm(token: 4, result: .rejected) == .stopRejected(needsRelease: false))
        #expect(tap.isOpen)
        #expect(tap.press(appA, nowNs: 2_050_000_000) == .stopTap(tapCfg, token: 5))
        #expect(tap.confirm(token: 5, result: .failedWithKeyDown) == .stopRejected(needsRelease: true))
        #expect(tap.isOpen)
        #expect(tap.press(appB, nowNs: 2_100_000_000) == .blockedByForeground)
        #expect(tap.press(VoiceTriggerContext(processID: 101, config: tapDoubaoCfg), nowNs: 2_100_000_000)
                == .stopTap(tapCfg, token: 6))

        let wasOpen = tap.reset()
        #expect(wasOpen)
        #expect(!tap.isOpen)
        #expect(tap.press(appB, nowNs: 3_000_000_000) == .startTap(tapDoubaoCfg, token: 7))
        #expect(tap.confirm(token: 6, result: .emitted) == .stale)
        #expect(tap.confirm(token: 7, result: .emitted) == .started)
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
            emit: { _, _ in emitCalls += 1; return .succeeded }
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
            emit: { _, _ in emitCalls += 1; return .succeeded }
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
            emit: { _, _ in emitCalls += 1; return .succeeded }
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
            emit: { _, _ in emitCalls += 1; return .succeeded }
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
            emit: { _, _ in .failedCleanly }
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
            emit: { _, _ in .failedCleanly }
        )
        #expect(stopOutcome == .rejected(.emitFailed, restoreIME: false))
        #expect(restoreCalls == 1)
        #expect(machine.shutdown() == nil)
    }

    private func runBeginWithPostResults(
        machine: inout VoiceTriggerStateMachine,
        config: VoiceTriggerConfig,
        isTapStop: Bool = false,
        postResults: [Bool],
        posts: inout [Bool],
        sleeps: inout [useconds_t],
        restoreCalls: inout Int
    ) -> VoiceTriggerExecutor.Outcome {
        var remaining = postResults
        var recordedPosts: [Bool] = []
        var recordedSleeps: [useconds_t] = []
        var restores = 0
        let outcome = VoiceTriggerExecutor.runBegin(
            machine: &machine,
            request: VoiceTriggerRequest(
                context: VoiceTriggerContext(processID: 101, config: config),
                isTapStop: isTapStop,
                currentProcess: { 101 }
            ),
            bumpRestoreGeneration: {},
            switchIME: { _ in },
            restoreIME: { _ in restores += 1 },
            emit: { emission, cfg in
                VoiceTriggerExecutor.emit(
                    emission,
                    config: cfg,
                    post: { down, _ in
                        recordedPosts.append(down)
                        return remaining.isEmpty ? false : remaining.removeFirst()
                    },
                    sleep: { recordedSleeps.append($0) }
                )
            }
        )
        posts.append(contentsOf: recordedPosts)
        sleeps.append(contentsOf: recordedSleeps)
        restoreCalls += restores
        return outcome
    }

    @Test func doubleTapSecondUpFailureRetainsKeyUpForEndAndShutdown() {
        var endMachine = VoiceTriggerStateMachine()
        var endPosts: [Bool] = []
        var endSleeps: [useconds_t] = []
        var endRestores = 0
        let endOutcome = runBeginWithPostResults(
            machine: &endMachine,
            config: doubleCfg,
            postResults: [true, true, true, false],
            posts: &endPosts,
            sleeps: &endSleeps,
            restoreCalls: &endRestores
        )
        #expect(endPosts == [true, false, true, false])
        #expect(endSleeps == [25_000, 80_000, 25_000])
        #expect(endOutcome == .rejected(.emitFailedWithKeyDown, restoreIME: true))
        #expect(endRestores == 1)
        #expect(endMachine.end(keepTapOpen: false) == .emitAndRestore(.init(config: doubleCfg, emission: .keyUp)))
        #expect(endMachine.end(keepTapOpen: false) == .none)
        #expect(endMachine.shutdown() == nil)

        var shutdownMachine = VoiceTriggerStateMachine()
        var shutdownPosts: [Bool] = []
        var shutdownSleeps: [useconds_t] = []
        var shutdownRestores = 0
        let shutdownOutcome = runBeginWithPostResults(
            machine: &shutdownMachine,
            config: doubleCfg,
            postResults: [true, true, true, false],
            posts: &shutdownPosts,
            sleeps: &shutdownSleeps,
            restoreCalls: &shutdownRestores
        )
        #expect(shutdownOutcome == .rejected(.emitFailedWithKeyDown, restoreIME: true))
        #expect(shutdownMachine.shutdown() == .init(config: doubleCfg, emission: .keyUp))
        #expect(shutdownMachine.shutdown() == nil)
        #expect(shutdownMachine.end(keepTapOpen: false) == .none)

        var repressMachine = VoiceTriggerStateMachine()
        var repressPosts: [Bool] = []
        var repressSleeps: [useconds_t] = []
        var repressRestores = 0
        let firstOutcome = runBeginWithPostResults(
            machine: &repressMachine,
            config: doubleCfg,
            postResults: [true, true, true, false],
            posts: &repressPosts,
            sleeps: &repressSleeps,
            restoreCalls: &repressRestores
        )
        #expect(firstOutcome == .rejected(.emitFailedWithKeyDown, restoreIME: true))
        #expect(repressMachine.begin(config: doubleCfg)
                == .init(cleanupBeforeStart: .init(config: doubleCfg, emission: .keyUp), emission: .doubleTap))
    }

    @Test func doubleTapFirstUpFailureShortCircuitsAndRetainsKeyUp() {
        var machine = VoiceTriggerStateMachine()
        var posts: [Bool] = []
        var sleeps: [useconds_t] = []
        var restoreCalls = 0
        let outcome = runBeginWithPostResults(
            machine: &machine,
            config: doubleCfg,
            postResults: [true, false],
            posts: &posts,
            sleeps: &sleeps,
            restoreCalls: &restoreCalls
        )
        #expect(posts == [true, false])
        #expect(sleeps == [25_000])
        #expect(outcome == .rejected(.emitFailedWithKeyDown, restoreIME: true))
        #expect(restoreCalls == 1)
        #expect(machine.end(keepTapOpen: false) == .emitAndRestore(.init(config: doubleCfg, emission: .keyUp)))
    }

    @Test func doubleTapCleanFailureAndSuccessPreserveExpectedCleanup() {
        var firstDownFailMachine = VoiceTriggerStateMachine()
        var firstDownPosts: [Bool] = []
        var firstDownSleeps: [useconds_t] = []
        var firstDownRestores = 0
        let firstDownOutcome = runBeginWithPostResults(
            machine: &firstDownFailMachine,
            config: doubleCfg,
            postResults: [false],
            posts: &firstDownPosts,
            sleeps: &firstDownSleeps,
            restoreCalls: &firstDownRestores
        )
        #expect(firstDownPosts == [true])
        #expect(firstDownSleeps.isEmpty)
        #expect(firstDownOutcome == .rejected(.emitFailed, restoreIME: true))
        #expect(firstDownRestores == 1)
        #expect(firstDownFailMachine.end(keepTapOpen: false) == .none)
        #expect(firstDownFailMachine.shutdown() == nil)

        var secondDownFailMachine = VoiceTriggerStateMachine()
        var secondDownPosts: [Bool] = []
        var secondDownSleeps: [useconds_t] = []
        var secondDownRestores = 0
        let secondDownOutcome = runBeginWithPostResults(
            machine: &secondDownFailMachine,
            config: doubleCfg,
            postResults: [true, true, false],
            posts: &secondDownPosts,
            sleeps: &secondDownSleeps,
            restoreCalls: &secondDownRestores
        )
        #expect(secondDownPosts == [true, false, true])
        #expect(secondDownSleeps == [25_000, 80_000])
        #expect(secondDownOutcome == .rejected(.emitFailed, restoreIME: true))
        #expect(secondDownRestores == 1)
        #expect(secondDownFailMachine.end(keepTapOpen: false) == .none)
        #expect(secondDownFailMachine.shutdown() == nil)

        var successEndMachine = VoiceTriggerStateMachine()
        var successEndPosts: [Bool] = []
        var successEndSleeps: [useconds_t] = []
        var successEndRestores = 0
        let successEndOutcome = runBeginWithPostResults(
            machine: &successEndMachine,
            config: doubleCfg,
            postResults: [true, true, true, true],
            posts: &successEndPosts,
            sleeps: &successEndSleeps,
            restoreCalls: &successEndRestores
        )
        #expect(successEndOutcome == .emitted(.doubleTap))
        #expect(successEndRestores == 0)
        #expect(successEndMachine.end(keepTapOpen: false) == .emitAndRestore(.init(config: doubleCfg, emission: .tap)))

        var successShutdownMachine = VoiceTriggerStateMachine()
        var successShutdownPosts: [Bool] = []
        var successShutdownSleeps: [useconds_t] = []
        var successShutdownRestores = 0
        let successShutdownOutcome = runBeginWithPostResults(
            machine: &successShutdownMachine,
            config: doubleCfg,
            postResults: [true, true, true, true],
            posts: &successShutdownPosts,
            sleeps: &successShutdownSleeps,
            restoreCalls: &successShutdownRestores
        )
        #expect(successShutdownOutcome == .emitted(.doubleTap))
        #expect(successShutdownMachine.shutdown() == .init(config: doubleCfg, emission: .tap))
    }

    @Test func partialTapAndCleanHoldFailureHandlePendingReleaseCorrectly() {
        var tapStartMachine = VoiceTriggerStateMachine()
        var tapStartPosts: [Bool] = []
        var tapStartSleeps: [useconds_t] = []
        var tapStartRestores = 0
        let tapStartOutcome = runBeginWithPostResults(
            machine: &tapStartMachine,
            config: tapDoubaoCfg,
            isTapStop: false,
            postResults: [true, false],
            posts: &tapStartPosts,
            sleeps: &tapStartSleeps,
            restoreCalls: &tapStartRestores
        )
        #expect(tapStartOutcome == .rejected(.emitFailedWithKeyDown, restoreIME: true))
        #expect(tapStartRestores == 1)
        #expect(tapStartMachine.shutdown() == .init(config: tapDoubaoCfg, emission: .keyUp))

        var tapStopMachine = VoiceTriggerStateMachine()
        var tapStopPosts: [Bool] = []
        var tapStopSleeps: [useconds_t] = []
        var tapStopRestores = 0
        let tapStopOutcome = runBeginWithPostResults(
            machine: &tapStopMachine,
            config: tapDoubaoCfg,
            isTapStop: true,
            postResults: [true, false],
            posts: &tapStopPosts,
            sleeps: &tapStopSleeps,
            restoreCalls: &tapStopRestores
        )
        #expect(tapStopOutcome == .rejected(.emitFailedWithKeyDown, restoreIME: false))
        #expect(tapStopRestores == 0)
        #expect(tapStopMachine.end(keepTapOpen: true) == .emitOnly(.init(config: tapDoubaoCfg, emission: .keyUp)))

        var holdFailMachine = VoiceTriggerStateMachine()
        var holdFailPosts: [Bool] = []
        var holdFailSleeps: [useconds_t] = []
        var holdFailRestores = 0
        let holdFailOutcome = runBeginWithPostResults(
            machine: &holdFailMachine,
            config: holdCfg,
            postResults: [false],
            posts: &holdFailPosts,
            sleeps: &holdFailSleeps,
            restoreCalls: &holdFailRestores
        )
        #expect(holdFailOutcome == .rejected(.emitFailed, restoreIME: true))
        #expect(holdFailRestores == 1)
        #expect(holdFailMachine.end(keepTapOpen: false) == .none)
        #expect(holdFailMachine.shutdown() == nil)
    }

    @Test func jevPanelVoiceSessionTapSubmitSendsClosingTapToStartedContext() {
        var session = JevPanelVoiceSession()
        let startedCtx = VoiceTriggerContext(processID: 101, config: tapDoubaoCfg)

        #expect(session.start(startedCtx) == .begin(startedCtx, token: 1))
        #expect(session.isActive)
        #expect(session.start(startedCtx) == .ignore)
        #expect(session.complete(token: 1, result: .emitted) == .end(keepTapOpen: true))
        #expect(session.isActive)

        #expect(session.stop() == .beginStopTap(startedCtx, token: 2))
        #expect(!session.isActive)
        #expect(session.stop() == .waitForPendingStop)
        #expect(session.complete(token: 2, result: .emitted) == .finishStop(endKeepTapOpen: false))
        #expect(session.stop() == .none)

        // hold 和 double 仍保持原有 end(keepTapOpen: false) 收尾。
        let holdCtx = VoiceTriggerContext(processID: 101, config: holdCfg)
        #expect(session.start(holdCtx) == .begin(holdCtx, token: 3))
        #expect(session.stop() == .end(keepTapOpen: false))

        let doubleCtx = VoiceTriggerContext(processID: 101, config: doubleCfg)
        #expect(session.start(doubleCtx) == .begin(doubleCtx, token: 4))
        #expect(session.stop() == .end(keepTapOpen: false))
    }

    @Test func jevPanelVoiceSessionTapFastStopAndPartialFailureHandling() {
        var session = JevPanelVoiceSession()
        let tapCtx = VoiceTriggerContext(processID: 101, config: tapDoubaoCfg)

        // tap 开始仍在发键时立刻提交/关闭：等开始成功后自动补发结束单击。
        #expect(session.start(tapCtx) == .begin(tapCtx, token: 1))
        #expect(session.stop() == .waitForPendingStart)
        #expect(!session.isActive)
        #expect(session.complete(token: 1, result: .emitted) == .beginStopTap(tapCtx, token: 2))
        #expect(session.complete(token: 2, result: .failedWithKeyDown) == .finishStop(endKeepTapOpen: true))

        // tap 开始直接拒发 + stopPending：直接结束且不补发多余 end。
        #expect(session.start(tapCtx) == .begin(tapCtx, token: 3))
        #expect(session.stop() == .waitForPendingStart)
        #expect(session.complete(token: 3, result: .rejected) == .finishStop(endKeepTapOpen: nil))

        // tap 开始按下成功但抬起失败 + stopPending：补发 end(keepTapOpen: false) 释放按键并收尾。
        #expect(session.start(tapCtx) == .begin(tapCtx, token: 4))
        #expect(session.stop() == .waitForPendingStart)
        #expect(session.complete(token: 4, result: .failedWithKeyDown) == .finishStop(endKeepTapOpen: false))

        // 非 pending 下部分失败：同样需要 end(keepTapOpen: false) 释放。
        #expect(session.start(tapCtx) == .begin(tapCtx, token: 5))
        #expect(session.complete(token: 5, result: .failedWithKeyDown) == .end(keepTapOpen: false))
        #expect(!session.isActive)
    }
}
