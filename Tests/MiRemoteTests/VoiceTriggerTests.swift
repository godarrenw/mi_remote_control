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
}
