import Testing
@testable import MiRemote

struct KeyInputTests {
    private final class Device {
        var id: UInt64 = 1
        var entries: [KeyRemapper.Entry] = []
        var writes: [KeyRemapper.Snapshot] = []
        var otherDevices: [KeyRemapper.Snapshot] = []
        var readable = true
        var reads = 0
        var writeMapping: (([KeyRemapper.Entry]) -> KeyRemapper.WriteResult)?

        func remapper() -> KeyRemapper {
            KeyRemapper(read: {
                self.reads += 1
                return self.readable
                    ? [KeyRemapper.Snapshot(serviceID: self.id, entries: self.entries)] + self.otherDevices
                    : nil
            }, write: { expected, entries in
                self.writes.append(KeyRemapper.Snapshot(serviceID: expected.serviceID, entries: entries))
                if let writeMapping = self.writeMapping { return writeMapping(entries) }
                self.entries = entries
                return .written
            })
        }
    }

    private let foreign = KeyRemapper.Entry(src: 0x700000004, dst: 0x700000005)

    @Test func exactlyTwelveStandardUsagesMapToF21() {
        let managedSources = Set(KeyRemapper.entries.map(\.src))
        #expect(managedSources == Set(RemoteKey.usageMap.keys.filter { $0 != 0xF1 }
            .map { 0x700000000 + UInt64($0) }))
        #expect(managedSources.count == 12)
        #expect(Set(KeyRemapper.entries.map(\.dst)) == [0x700000070])
    }

    @Test func scopedReadbackParsesAllServiceRowsAndRejectsMalformedMappings() throws {
        #expect(KeyRemapper.parseMappings("") == [])
        #expect(KeyRemapper.parseMappings("RegistryID Key Value\n") == [])
        #expect(KeyRemapper.parseMappings("(null)") == nil)
        #expect(KeyRemapper.parseMappings("100001209 UserKeyMapping (null)\n100001209 UserKeyMapping (null)") == nil)
        #expect(KeyRemapper.parseMappings("100001209 UserKeyMapping ( { HIDKeyboardModifierMappingSrc = 1; } )") == nil)

        let empty = KeyRemapper.Snapshot(serviceID: 0x100001209, entries: [])
        #expect(KeyRemapper.parseMappings("100001209 UserKeyMapping (\n)\n") == [empty])
        let mapped = try #require(KeyRemapper.parseMappings("""
            RegistryID Key Value
            100001209 UserKeyMapping (null)
            100001210 UserKeyMapping (
                {
                    HIDKeyboardModifierMappingSrc = 30064771076;
                    HIDKeyboardModifierMappingDst = 0x700000005;
                }
            )
            """))
        #expect(mapped == [empty, KeyRemapper.Snapshot(serviceID: 0x100001210, entries: [foreign])])
    }

    @Test func conflictsAndReadFailureNeverWrite() {
        let device = Device()
        let remapper = device.remapper()
        let owned = KeyRemapper.entries[0]
        for entries in [[owned], [KeyRemapper.Entry(src: owned.src, dst: owned.dst + 1)],
                        [KeyRemapper.Entry(src: 0x700000070, dst: foreign.dst)]] {
            device.entries = entries
            #expect(!remapper.install())
            #expect(remapper.restore())
            #expect(device.entries == entries)
        }
        device.readable = false
        #expect(!remapper.install())
        #expect(device.writes.isEmpty)
    }

    @Test func installAndRepeatedRestorePreserveForeignMappings() {
        let device = Device()
        device.entries = [foreign]
        let remapper = device.remapper()
        #expect(remapper.install())
        #expect(remapper.verify())
        #expect(remapper.install())
        #expect(device.writes.count == 1)
        let extra = KeyRemapper.Entry(src: 0x700000007, dst: 0x700000008)
        device.entries.append(extra)
        #expect(remapper.restore())
        #expect(remapper.restore())
        #expect(device.entries == [foreign, extra])
        #expect(device.writes.count == 2)
    }

    @Test func restorePreservesChangedEntriesAndDiscardsOwnershipOnReconnect() {
        let device = Device()
        let remapper = device.remapper()
        #expect(remapper.install())
        let changed = KeyRemapper.Entry(src: device.entries[0].src, dst: foreign.dst)
        device.entries[0] = changed
        #expect(!remapper.verify())
        #expect(remapper.restore())
        #expect(device.entries == [changed])
        device.entries.removeAll()
        #expect(remapper.install())
        device.id += 1
        device.entries = [foreign]
        #expect(remapper.restore())
        #expect(device.entries == [foreign])
        #expect(device.writes.count == 3)
    }

    @Test func installFailureRetainsOwnershipForLaterCleanup() {
        let device = Device()
        let remapper = device.remapper()
        let foreign = self.foreign
        device.entries = [foreign]
        device.writeMapping = { [weak device] entries in
            if entries.count > 1 { device?.entries = Array(entries.prefix(2)) }
            return .failed
        }
        #expect(!remapper.install())
        #expect(device.entries.count == 2)
        #expect(device.writes.count == 1)
        device.writeMapping = nil
        #expect(remapper.restore())
        #expect(device.entries == [foreign])
    }

    @Test func unreadableInstallReadbackDefersCleanupToNextPass() {
        let device = Device()
        device.entries = [foreign]
        let remapper = device.remapper()
        device.writeMapping = { [weak device] entries in
            device?.entries = entries
            device?.readable = false
            return .written
        }

        #expect(!remapper.install())
        #expect(device.reads == 2)
        #expect(device.writes.count == 1)
        #expect(!remapper.restore())
        #expect(device.reads == 3)
        #expect(device.writes.count == 1)

        device.readable = true
        device.writeMapping = nil
        #expect(remapper.restore())
        #expect(device.entries == [foreign])
    }

    @Test func ambiguousServicesBlockInstallButRestoreStillTargetsOwner() {
        let device = Device()
        let remapper = device.remapper()
        let other = KeyRemapper.Snapshot(serviceID: 2, entries: KeyRemapper.entries)
        device.otherDevices = [other]
        #expect(!remapper.install())
        #expect(device.writes.isEmpty)
        device.otherDevices = []
        #expect(remapper.install())

        device.otherDevices = [other]
        #expect(!remapper.verify())
        #expect(remapper.restore())
        #expect(device.writes.map(\.serviceID) == [1, 1])
        #expect(device.entries.isEmpty)
        #expect(device.otherDevices == [other])
    }

    @Test func unreadableMappingRetainsOwnerForRetry() {
        let device = Device()
        device.entries = [foreign]
        let remapper = device.remapper()
        #expect(remapper.install())

        device.readable = false
        #expect(!remapper.restore())
        #expect(device.writes.count == 1)
        #expect(device.entries == [foreign] + KeyRemapper.entries)

        device.readable = true
        #expect(remapper.restore())
        #expect(device.entries == [foreign])
    }

    @Test func skippedWriteDoesNotClaimSomeoneElsesMapping() {
        let device = Device()
        let remapper = device.remapper()
        device.writeMapping = { [weak device] _ in
            device?.entries = KeyRemapper.entries
            return .skipped
        }
        #expect(!remapper.install())
        #expect(remapper.restore())
        #expect(device.entries == KeyRemapper.entries)
        #expect(device.writes.count == 1)
    }

    @Test func staleDirectionRecoversAfterQuietButContinuousReportsStayDeduplicated() {
        var filter = KeyPressFilter()
        let quiet = KeyPressFilter.directionQuietNs
        func down(at time: UInt64) -> ButtonEvent { ButtonEvent(key: .up, isDown: true, timeNs: time) }

        #expect(filter.accept(down(at: 0)) == .forward)
        for n in UInt64(1)...10 {
            #expect(filter.accept(down(at: n * (quiet / 2))) == .ignore)
        }
        #expect(filter.accept(down(at: 6 * quiet)) == .recover)
        #expect(filter.accept(down(at: 6 * quiet + 1)) == .ignore)
        #expect(filter.accept(ButtonEvent(key: .up, isDown: false, timeNs: 6 * quiet + 2)) == .forward)
        #expect(filter.accept(down(at: 6 * quiet + 3)) == .forward)
    }

    @Test func repeatRoutingAndPermissionRevocationWithVirtualClock() {
        #expect(MappingEngine.directionRepeatSelfCheck())
    }

    @Test func repairDuringPeriodicVerificationWaitsForFreshRead() {
        let repairs = KeyInputService.RepairBatches()
        var results: [Bool] = []

        repairs.begin()
        repairs.enqueue { results.append($0) }
        repairs.finish(true)
        #expect(results.isEmpty)
        #expect(repairs.hasQueued)

        repairs.begin()
        repairs.finish(false)
        #expect(results == [false])
        #expect(!repairs.hasQueued)
    }

    @Test func completedRepairBatchLeavesLaterRequestsQueued() {
        let repairs = KeyInputService.RepairBatches()
        var results: [String] = []
        repairs.enqueue { success in
            results.append("first:\(success)")
            repairs.enqueue { results.append("from callback:\($0)") }
        }

        repairs.begin()
        repairs.enqueue { results.append("second:\($0)") }
        repairs.finish(true)
        #expect(results == ["first:true"])

        repairs.begin()
        repairs.finish(false)
        #expect(results == ["first:true", "second:false", "from callback:false"])
        #expect(!repairs.hasQueued)
    }

    @Test func failedVerificationCarriesBothBatchesIntoReinstall() {
        let repairs = KeyInputService.RepairBatches()
        var results: [String] = []
        repairs.enqueue { results.append("first:\($0)") }

        repairs.begin()
        repairs.enqueue { results.append("second:\($0)") }
        repairs.retry()
        #expect(results.isEmpty)

        repairs.begin()
        repairs.enqueue { results.append("third:\($0)") }
        repairs.finish(true)
        #expect(results == ["first:true", "second:true"])

        repairs.begin()
        repairs.finish(false)
        #expect(results == ["first:true", "second:true", "third:false"])
    }

    @Test func cancellingRepairsDrainsBothBatchesExactlyOnce() {
        let repairs = KeyInputService.RepairBatches()
        var results: [String] = []
        repairs.enqueue { results.append("first:\($0)") }

        repairs.begin()
        repairs.enqueue { results.append("second:\($0)") }
        repairs.cancel()
        repairs.finish(true)
        #expect(results == ["first:false", "second:false"])
        #expect(!repairs.hasQueued)
    }

    @Test func revocationInvalidatesGenerationUntilVerifiedReopen() throws {
        var haveAccessibility = true
        var haveInputMonitoring = true
        let gate = KeyInputGate { haveAccessibility && haveInputMonitoring }
        #expect(gate.token == nil)
        #expect(gate.open())
        let first = try #require(gate.token)
        #expect(gate.allows(first))
        haveAccessibility = false
        #expect(!gate.allows(first))
        #expect(!gate.open())
        haveAccessibility = true
        #expect(!gate.allows(first))
        #expect(gate.open())
        let second = try #require(gate.token)
        #expect(!gate.allows(first))
        #expect(gate.allows(second))
        haveInputMonitoring = false
        #expect(!gate.allows(second))
        #expect(gate.token == nil)
    }
}
