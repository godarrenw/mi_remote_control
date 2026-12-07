import Testing
@testable import MiRemote

struct KeyInputTests {
    private final class Device {
        var id: UInt64 = 1
        var entries: [KeyRemapper.Entry] = []
        var writes: [[KeyRemapper.Entry]] = []
        var readable = true
        var writeMapping: (([KeyRemapper.Entry]) -> Bool)?

        func remapper() -> KeyRemapper {
            KeyRemapper(read: {
                self.readable ? KeyRemapper.Snapshot(serviceID: self.id, entries: self.entries) : nil
            }, write: { entries in
                self.writes.append(entries)
                if let writeMapping = self.writeMapping { return writeMapping(entries) }
                self.entries = entries
                return true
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

    @Test func scopedReadbackRequiresUnambiguousServiceAndValidMapping() throws {
        #expect(KeyRemapper.parse("") == nil)
        #expect(KeyRemapper.parse("RegistryID Key Value\n") == nil)
        #expect(KeyRemapper.parse("(null)") == nil)
        #expect(KeyRemapper.parse("100001209 UserKeyMapping (null)\n100001210 UserKeyMapping (null)") == nil)
        #expect(KeyRemapper.parse("100001209 UserKeyMapping ()\n100001210 UserKeyMapping ()") == nil)
        #expect(KeyRemapper.parse("100001209 UserKeyMapping ( { HIDKeyboardModifierMappingSrc = 1; } )") == nil)

        let empty = try #require(KeyRemapper.parse("RegistryID Key Value\n100001209 UserKeyMapping (null)\n"))
        #expect(empty.serviceID == 0x100001209)
        #expect(empty.entries == [])
        #expect(KeyRemapper.parse("100001209 UserKeyMapping (\n)\n") == empty)
        let mapped = try #require(KeyRemapper.parse("""
            100001209 UserKeyMapping (
                {
                    HIDKeyboardModifierMappingSrc = 30064771076;
                    HIDKeyboardModifierMappingDst = 0x700000005;
                }
            )
            """))
        #expect(mapped.entries == [foreign])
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

    @Test func installFailureRollsBackPartialWriteAndCleanupCanRetry() {
        let device = Device()
        let remapper = device.remapper()
        let foreign = self.foreign
        device.entries = [foreign]
        device.writeMapping = { [weak device] entries in
            if entries.count > 1 { device?.entries = Array(entries.prefix(2)) }
            return false
        }
        #expect(!remapper.install())
        #expect(!remapper.verify())
        #expect(device.entries.count == 2)
        #expect(device.writes.last == [foreign])
        device.writeMapping = nil
        #expect(remapper.restore())
        #expect(device.entries == [foreign])
    }

    @Test func repeatRoutingAndPermissionRevocationWithVirtualClock() {
        #expect(MappingEngine.directionRepeatSelfCheck())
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
