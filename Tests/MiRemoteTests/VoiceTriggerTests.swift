import Testing
@testable import MiRemote

struct VoiceTriggerTests {
    private let tapCfg = VoiceTriggerConfig(keyName: "fn", mode: .tap, imeBundlePrefix: nil)
    private let doubleCfg = VoiceTriggerConfig(keyName: "right_option", mode: .double,
                                               imeBundlePrefix: "com.bytedance.inputmethod")
    private let holdCfg = VoiceTriggerConfig(keyName: "right_option", mode: .hold,
                                             imeBundlePrefix: "com.bytedance.inputmethod")
    private let coalesceNs = VoiceTriggerPlan.tapCoalesceMs * 1_000_000

    @Test func tapModeEmitsOnlyOnBeginAndCoalescesBounce() {
        var machine = VoiceTriggerStateMachine()
        let firstBegin = machine.begin(config: tapCfg, nowNs: 1_000_000_000)
        #expect(firstBegin == .init(cleanupBeforeStart: nil, emission: .tap))
        #expect(machine.end(fallbackConfig: tapCfg) == .restoreOnly(tapCfg))

        // Rapid bounce within 250ms is coalesced on begin and emits nothing on end.
        let bounceBegin = machine.begin(config: tapCfg, nowNs: 1_000_000_000 + coalesceNs - 1)
        #expect(bounceBegin == .init(cleanupBeforeStart: nil, emission: .none))
        #expect(machine.end(fallbackConfig: tapCfg) == .restoreOnly(tapCfg))

        // Second deliberate press after 250ms toggles recording off with one tap.
        let secondBegin = machine.begin(config: tapCfg, nowNs: 1_000_000_000 + coalesceNs)
        #expect(secondBegin == .init(cleanupBeforeStart: nil, emission: .tap))
        #expect(machine.end(fallbackConfig: tapCfg) == .restoreOnly(tapCfg))
        #expect(machine.shutdown(fallbackConfig: tapCfg) == nil)
    }

    @Test func doubleModeCompletesStartAndSingleTapEnd() {
        var machine = VoiceTriggerStateMachine()

        // First press starts with double-tap; duplicate begin while active is ignored; end completes with single tap.
        #expect(machine.begin(config: doubleCfg, nowNs: 2_000_000_000) == .init(cleanupBeforeStart: nil, emission: .doubleTap))
        #expect(machine.begin(config: doubleCfg, nowNs: 2_050_000_000) == .init(cleanupBeforeStart: nil, emission: .none))
        #expect(machine.end(fallbackConfig: doubleCfg) == .emitAndRestore(.init(config: doubleCfg, emission: .tap)))

        // Spurious unmatched end does nothing.
        #expect(machine.end(fallbackConfig: doubleCfg) == .none)

        // Rapid jitter restart within 250ms is coalesced without reopening a double session, so its end emits nothing.
        #expect(machine.begin(config: doubleCfg, nowNs: 2_000_000_000 + coalesceNs - 1) == .init(cleanupBeforeStart: nil, emission: .none))
        #expect(machine.end(fallbackConfig: doubleCfg) == .restoreOnly(doubleCfg))

        // Shutdown mid-session closes an active double-mode recording with one tap.
        #expect(machine.begin(config: doubleCfg, nowNs: 4_000_000_000) == .init(cleanupBeforeStart: nil, emission: .doubleTap))
        #expect(machine.shutdown(fallbackConfig: doubleCfg) == .init(config: doubleCfg, emission: .tap))
        #expect(machine.shutdown(fallbackConfig: doubleCfg) == nil)
    }

    @Test func holdModeSymmetricallyReleasesOnConfigSwitchAndShutdown() {
        var machine = VoiceTriggerStateMachine()
        #expect(machine.begin(config: holdCfg, nowNs: 1_000) == .init(cleanupBeforeStart: nil, emission: .keyDown))
        #expect(machine.begin(config: holdCfg, nowNs: 2_000) == .init(cleanupBeforeStart: nil, emission: .none))
        #expect(machine.end(fallbackConfig: holdCfg) == .scheduleHoldRelease(holdCfg))
        #expect(machine.completeHoldRelease() == .init(config: holdCfg, emission: .keyUp))

        // Switching from active double session to tap emits cleanup tap on old config first.
        #expect(machine.begin(config: doubleCfg, nowNs: 5_000_000_000) == .init(cleanupBeforeStart: nil, emission: .doubleTap))
        let switchToTap = machine.begin(config: tapCfg, nowNs: 6_000_000_000)
        #expect(switchToTap == .init(cleanupBeforeStart: .init(config: doubleCfg, emission: .tap), emission: .tap))
        #expect(machine.end(fallbackConfig: tapCfg) == .restoreOnly(tapCfg))

        // Switching from active hold session releases old modifier key before starting tap.
        #expect(machine.begin(config: holdCfg, nowNs: 7_000_000_000) == .init(cleanupBeforeStart: nil, emission: .keyDown))
        let switchHoldToTap = machine.begin(config: tapCfg, nowNs: 8_000_000_000)
        #expect(switchHoldToTap == .init(cleanupBeforeStart: .init(config: holdCfg, emission: .keyUp), emission: .tap))
        #expect(machine.shutdown(fallbackConfig: holdCfg) == nil)
    }
}
