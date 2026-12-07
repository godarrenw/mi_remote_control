import Foundation
import IOKit.hidsystem
import os

/// Owns only the F21 entries written to the currently matched HID service.
/// All operations are serialized by the input service on the main thread.
final class KeyRemapper {
    struct Entry: Hashable {
        let src: UInt64
        let dst: UInt64

        static let sourceKey = "HIDKeyboardModifierMappingSrc"
        static let destinationKey = "HIDKeyboardModifierMappingDst"
    }

    struct Snapshot: Equatable {
        let serviceID: UInt64
        let entries: [Entry]
    }

    enum WriteResult {
        case skipped, failed, written
    }

    private static let keyboardPage: UInt64 = 0x700000000
    private static let f21 = keyboardPage + 0x70
    static let entries = RemoteKey.usageMap.keys.sorted().filter { $0 != 0xF1 }.map {
        Entry(src: keyboardPage + UInt64($0), dst: f21)
    }
    private static let sources = Set(entries.map(\.src))

    private let read: () -> [Snapshot]?
    private let write: (Snapshot, [Entry]) -> WriteResult
    private let report: (String) -> Void
    private var owner: UInt64?

    init(read: @escaping () -> [Snapshot]?, write: @escaping (Snapshot, [Entry]) -> WriteResult,
         report: @escaping (String) -> Void = { _ in }) {
        self.read = read
        self.write = write
        self.report = report
    }

    convenience init(report: @escaping (String) -> Void) {
        self.init(read: Self.deviceMappings, write: Self.writeMapping, report: report)
    }

    func verify() -> Bool {
        guard let owner, let matches = read(), matches.count == 1,
              let current = matches.first, current.serviceID == owner else { return false }
        return Self.mappingSatisfied(current.entries)
    }

    static func mappingSatisfied(_ entries: [Entry]) -> Bool {
        let managed = entries.filter { sources.contains($0.src) }
        return managed.count == Self.entries.count && Set(managed) == Set(Self.entries)
            && !entries.contains { $0.src == f21 }
    }

    func install() -> Bool {
        if owner != nil {
            if verify() { return true }
            guard restore() else { return false }
        }
        guard let matches = read(), matches.count == 1, let current = matches.first else { return false }
        guard !current.entries.contains(where: { Self.sources.contains($0.src) || $0.src == Self.f21 }) else {
            report("遥控器已有冲突的 UserKeyMapping，已跳过安装")
            return false
        }

        let result = write(current, current.entries + Self.entries)
        // Once a write has been attempted, failed read-back still requires cleanup.
        guard result != .skipped else { return false }
        owner = current.serviceID
        if result == .written, verify() { return true }
        report("F21 映射写入或读回失败，按键入口保持关闭")
        _ = restore()
        return false
    }

    @discardableResult
    func restore() -> Bool {
        guard let owner else { return true }
        guard let matches = read() else { return false }
        guard let current = matches.first(where: { $0.serviceID == owner }) else {
            // The old HID service is gone. Its per-service mapping is gone with it.
            self.owner = nil
            return true
        }

        let owned = Set(Self.entries)
        let restored = current.entries.filter { !owned.contains($0) }
        if restored != current.entries {
            let writeResult = write(current, restored)
            guard let matches = read() else { return false }
            if let updated = matches.first(where: { $0.serviceID == owner }),
               !Set(updated.entries).isDisjoint(with: owned) {
                report("F21 映射恢复失败")
                return false
            }
            if writeResult == .failed { report("已读回确认 F21 映射移除") }
        }
        self.owner = nil
        return true
    }

    static func deviceMapping() -> Snapshot? {
        guard let matches = deviceMappings(), matches.count == 1 else { return nil }
        return matches.first
    }

    private static func deviceMappings() -> [Snapshot]? {
        readHidutil().flatMap(parseMappings)
    }

    /// Parse every service row so recovery can find its owner among identical devices.
    /// Successful hidutil queries with no matches emit no rows.
    static func parseMappings(_ output: String) -> [Snapshot]? {
        let header = #"^\s*(?:RegistryID[ \t]+Key[ \t]+Value[ \t]*(?:\r?\n|$))?"#
        let body = output.replacingOccurrences(of: header, with: "", options: .regularExpression)
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let row = #"(?m)^[ \t]*(?:0[xX])?([0-9a-fA-F]+)[ \t]+UserKeyMapping[ \t]+"#
        guard let regex = try? NSRegularExpression(pattern: row) else { return nil }
        let text = body as NSString
        let matches = regex.matches(in: body, range: NSRange(location: 0, length: text.length))
        guard let first = matches.first, first.range.location == 0 else { return nil }

        var result: [Snapshot] = []
        var seen: Set<UInt64> = []
        for (index, match) in matches.enumerated() {
            let start = NSMaxRange(match.range)
            let end = index + 1 < matches.count ? matches[index + 1].range.location : text.length
            guard let id = UInt64(text.substring(with: match.range(at: 1)), radix: 16),
                  seen.insert(id).inserted,
                  let entries = parseEntries(text.substring(with: NSRange(location: start, length: end - start)))
            else { return nil }
            result.append(Snapshot(serviceID: id, entries: entries))
        }
        return result
    }

    private static func parseEntries(_ rawValue: String) -> [Entry]? {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if value == "(null)" { return [] }
        // hidutil prints an OpenStep plist, where numeric values decode as strings.
        guard let raw = try? PropertyListSerialization.propertyList(from: Data(value.utf8),
                    options: [], format: nil) as? [[String: String]] else { return nil }
        var entries: [Entry] = []
        for item in raw {
            guard item.count == 2, let src = item[Entry.sourceKey].flatMap(number),
                  let dst = item[Entry.destinationKey].flatMap(number) else { return nil }
            entries.append(Entry(src: src, dst: dst))
        }
        // Reject trailing rows even if the plist parser accepted a value prefix.
        guard value.first == "(", value.last == ")", !value.contains("UserKeyMapping") else { return nil }
        return entries
    }

    private static func number(_ value: String) -> UInt64? {
        if value.hasPrefix("0x") { return UInt64(value.dropFirst(2), radix: 16) }
        return UInt64(value)
    }

    private static func writeMapping(expected: Snapshot, entries: [Entry]) -> WriteResult {
        let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
        return withExtendedLifetime(client) {
            guard let services = IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient],
                  let service = services.first(where: {
                      (IOHIDServiceClientGetRegistryID($0) as? NSNumber)?.uint64Value == expected.serviceID
                  }) else { return .skipped }

            // The registry ID pins the write to the service we read. Recheck the table just
            // before replacing it so a change since hidutil's read can be retried safely.
            // IOKit has no atomic compare-and-set for this property, so concurrent writers
            // can still race between this check and the set.
            let key = "UserKeyMapping" as CFString
            let src = Entry.sourceKey
            let dst = Entry.destinationKey
            let mapping = entries.map { [src: $0.src, dst: $0.dst] } as NSArray
            let current = IOHIDServiceClientCopyProperty(service, key)
            if let current {
                guard let raw = current as? [[String: UInt64]],
                      raw == expected.entries.map({ [src: $0.src, dst: $0.dst] }) else { return .skipped }
            } else if !expected.entries.isEmpty {
                return .skipped
            }

            return IOHIDServiceClientSetProperty(service, key, mapping) ? .written : .failed
        }
    }

    private static func readHidutil() -> String? {
        let vendor = RemoteIdentity.vendorID
        let product = RemoteIdentity.productID
        guard (1...0xffff).contains(vendor), (1...0xffff).contains(product) else { return nil }
        let matching = #"{"VendorID":\#(vendor),"ProductID":\#(product)}"#
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil")
        process.arguments = ["property", "--matching", matching, "--get", "UserKeyMapping"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        let drained = DispatchSemaphore(value: 0)
        let output = OSAllocatedUnfairLock(initialState: Data())
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return nil }
        DispatchQueue.global().async {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            output.withLock { $0 = data }
            drained.signal()
        }

        let deadline = DispatchTime.now() + .seconds(2)
        guard exited.wait(timeout: deadline) == .success else {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            _ = exited.wait(timeout: .now() + .milliseconds(250))
            return nil
        }
        guard drained.wait(timeout: deadline) == .success, process.terminationStatus == 0,
              let text = output.withLock({ String(data: $0, encoding: .utf8) }),
              !text.contains("bad matching string:") else { return nil }
        return text
    }
}
