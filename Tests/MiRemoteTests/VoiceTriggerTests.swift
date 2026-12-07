import Testing
@testable import MiRemote

struct VoiceTriggerTests {
    private let tapCfg = VoiceTriggerConfig(keyName: "fn", mode: .tap, imeBundlePrefix: nil)
    private let tapDoubaoCfg = VoiceTriggerConfig(keyName: "fn", mode: .tap,
                                                  imeBundlePrefix: "com.bytedance.inputmethod")
    private let otherTapCfg = VoiceTriggerConfig(keyName: "f13", mode: .tap, imeBundlePrefix: nil)
    private let doubleCfg = VoiceTriggerConfig(keyName: "right_option", mode: .double,
                                               imeBundlePrefix: "com.bytedance.inputmethod")
    private let holdCfg = VoiceTriggerConfig(keyName: "right_option", mode: .hold,
                                             imeBundlePrefix: "com.bytedance.inputmethod")
    private let coalesceNs = VoiceTriggerPlan.tapCoalesceMs * 1_000_000

    @Test func tapModeEmitsOnlyOnBeginRestoresIMEOnlyOnSecondPressAndScopesCoalesce() {
        var machine = VoiceTriggerStateMachine()

        // Press 1 starts recording: emits one tap and does NOT restore IME on release.
        let firstBegin = machine.begin(config: tapDoubaoCfg, nowNs: 1_000_000_000)
        #expect(firstBegin == .init(cleanupBeforeStart: nil, emission: .tap))
        #expect(machine.end(fallbackConfig: tapDoubaoCfg) == .none)

        // Rapid bounce within 250ms is coalesced and keeps recording active (still no IME restore).
        let bounceBegin = machine.begin(config: tapDoubaoCfg, nowNs: 1_000_000_000 + coalesceNs - 1)
        #expect(bounceBegin == .init(cleanupBeforeStart: nil, emission: .none))
        #expect(machine.end(fallbackConfig: tapDoubaoCfg) == .none)

        // Press 2 after 250ms ends recording with one tap and schedules IME restore on release.
        let secondBegin = machine.begin(config: tapDoubaoCfg, nowNs: 1_000_000_000 + coalesceNs)
        #expect(secondBegin == .init(cleanupBeforeStart: nil, emission: .tap))
        #expect(machine.end(fallbackConfig: tapDoubaoCfg) == .restoreOnly(tapDoubaoCfg))
        #expect(machine.end(fallbackConfig: tapDoubaoCfg) == .none)

        // Press 3 starts a new recording cleanly without restoring IME on release.
        #expect(machine.begin(config: tapDoubaoCfg, nowNs: 3_000_000_000) == .init(cleanupBeforeStart: nil, emission: .tap))
        #expect(machine.end(fallbackConfig: tapDoubaoCfg) == .none)

        // Switching to another app's tap config within 250ms is NOT coalesced by the previous config.
        #expect(machine.begin(config: otherTapCfg, nowNs: 3_050_000_000) == .init(cleanupBeforeStart: nil, emission: .tap))
        #expect(machine.end(fallbackConfig: otherTapCfg) == .none)
        #expect(machine.shutdown(fallbackConfig: otherTapCfg) == nil)
    }

    @Test func doubleModeCompletesStartAndSingleTapEndIncludingQuickRestart() {
        var machine = VoiceTriggerStateMachine()

        // First press starts with double-tap; duplicate begin while active is ignored; end completes with single tap.
        #expect(machine.begin(config: doubleCfg, nowNs: 2_000_000_000) == .init(cleanupBeforeStart: nil, emission: .doubleTap))
        #expect(machine.begin(config: doubleCfg, nowNs: 2_050_000_000) == .init(cleanupBeforeStart: nil, emission: .none))
        #expect(machine.end(fallbackConfig: doubleCfg) == .emitAndRestore(.init(config: doubleCfg, emission: .tap)))

        // Spurious unmatched end does nothing.
        #expect(machine.end(fallbackConfig: doubleCfg) == .none)

        // Quick restart within 250ms after ending previous double session starts a new double session (not swallowed).
        #expect(machine.begin(config: doubleCfg, nowNs: 2_180_000_000) == .init(cleanupBeforeStart: nil, emission: .doubleTap))
        #expect(machine.end(fallbackConfig: doubleCfg) == .emitAndRestore(.init(config: doubleCfg, emission: .tap)))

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
        #expect(machine.end(fallbackConfig: tapCfg) == .none)

        // Switching from active hold session releases old modifier key before starting tap.
        #expect(machine.begin(config: holdCfg, nowNs: 7_000_000_000) == .init(cleanupBeforeStart: nil, emission: .keyDown))
        let switchHoldToTap = machine.begin(config: tapCfg, nowNs: 8_000_000_000)
        #expect(switchHoldToTap == .init(cleanupBeforeStart: .init(config: holdCfg, emission: .keyUp), emission: .tap))
        #expect(machine.shutdown(fallbackConfig: holdCfg) == nil)
    }
}
