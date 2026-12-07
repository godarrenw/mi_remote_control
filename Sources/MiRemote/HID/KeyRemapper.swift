import Foundation
import os

/// Owns only the F21 entries written to the currently matched HID service.
/// All operations are serialized by the input service on the main thread.
final class KeyRemapper {
    struct Entry: Hashable, Codable {
        let src: UInt64
        let dst: UInt64

        enum CodingKeys: String, CodingKey {
            case src = "HIDKeyboardModifierMappingSrc"
            case dst = "HIDKeyboardModifierMappingDst"
        }
    }

    struct Snapshot: Equatable {
        let serviceID: UInt64
        let entries: [Entry]
    }

    private static let keyboardPage: UInt64 = 0x700000000
    private static let f21 = keyboardPage + 0x70
    static let entries = RemoteKey.usageMap.keys.sorted().filter { $0 != 0xF1 }.map {
        Entry(src: keyboardPage + UInt64($0), dst: f21)
    }
    private static let sources = Set(entries.map(\.src))

    private let read: () -> Snapshot?
    private let write: ([Entry]) -> Bool
    private let report: (String) -> Void
    private var owner: UInt64?

    init(read: @escaping () -> Snapshot?, write: @escaping ([Entry]) -> Bool,
         report: @escaping (String) -> Void = { _ in }) {
        self.read = read
        self.write = write
        self.report = report
    }

    convenience init(report: @escaping (String) -> Void) {
        self.init(read: Self.deviceMapping, write: { entries in
            struct Payload: Encodable { let UserKeyMapping: [Entry] }
            guard let data = try? JSONEncoder().encode(Payload(UserKeyMapping: entries)),
                  let json = String(data: data, encoding: .utf8) else { return false }
            return Self.hidutil(["--set", json]) != nil
        }, report: report)
    }

    func verify() -> Bool {
        guard let owner, let current = read(), current.serviceID == owner else { return false }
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
        guard let current = read() else { return false }
        guard !current.entries.contains(where: { Self.sources.contains($0.src) || $0.src == Self.f21 }) else {
            report("遥控器已有冲突的 UserKeyMapping，已跳过安装")
            return false
        }

        // Claim before the write. A command error or timeout may occur after a partial write.
        owner = current.serviceID
        if write(current.entries + Self.entries), verify() { return true }
        report("F21 映射写入或读回失败，按键入口保持关闭")
        _ = restore()
        return false
    }

    @discardableResult
    func restore() -> Bool {
        guard let owner else { return true }
        guard let current = read() else { return false }
        guard current.serviceID == owner else {
            // The old HID service is gone. Its per-service mapping is gone with it.
            self.owner = nil
            return true
        }

        let owned = Set(Self.entries)
        let restored = current.entries.filter { !owned.contains($0) }
        if restored != current.entries {
            let wrote = write(restored)
            guard let result = read(), result.serviceID == owner,
                  Set(result.entries).isDisjoint(with: owned) else {
                report("F21 映射恢复失败")
                return false
            }
            if !wrote { report("已读回确认 F21 映射移除") }
        }
        self.owner = nil
        return true
    }

    static func deviceMapping() -> Snapshot? {
        hidutil(["--get", "UserKeyMapping"]).flatMap(parse)
    }

    /// Require exactly one service row. Empty output or ambiguous service matches
    /// cannot prove the target or establish a snapshot for restoration.
    static func parse(_ output: String) -> Snapshot? {
        let header = #"^\s*(?:RegistryID[ \t]+Key[ \t]+Value[ \t]*\r?\n)?[ \t]*(?:0x)?([0-9a-fA-F]+)[ \t]+UserKeyMapping[ \t]+([\s\S]+?)\s*$"#
        guard let regex = try? NSRegularExpression(pattern: header),
              let match = regex.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)),
              let idRange = Range(match.range(at: 1), in: output),
              let serviceID = UInt64(output[idRange], radix: 16),
              let valueRange = Range(match.range(at: 2), in: output) else { return nil }

        let value = output[valueRange].trimmingCharacters(in: .whitespacesAndNewlines)
        if value == "(null)" { return Snapshot(serviceID: serviceID, entries: []) }
        // hidutil prints an OpenStep plist, where numeric values decode as strings.
        guard let raw = try? PropertyListSerialization.propertyList(from: Data(value.utf8),
                    options: [], format: nil) as? [[String: String]] else { return nil }
        var entries: [Entry] = []
        for item in raw {
            guard item.count == 2, let src = item[Entry.CodingKeys.src.rawValue].flatMap(number),
                  let dst = item[Entry.CodingKeys.dst.rawValue].flatMap(number) else { return nil }
            entries.append(Entry(src: src, dst: dst))
        }
        // Reject trailing rows even if the plist parser accepted a value prefix.
        guard value.first == "(", value.last == ")", !value.contains("UserKeyMapping") else { return nil }
        return Snapshot(serviceID: serviceID, entries: entries)
    }

    private static func number(_ value: String) -> UInt64? {
        if value.hasPrefix("0x") { return UInt64(value.dropFirst(2), radix: 16) }
        return UInt64(value)
    }

    private static func hidutil(_ arguments: [String]) -> String? {
        let vendor = RemoteIdentity.vendorID
        let product = RemoteIdentity.productID
        guard (1...0xffff).contains(vendor), (1...0xffff).contains(product) else { return nil }
        let matching = #"{"VendorID":\#(vendor),"ProductID":\#(product)}"#
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil")
        process.arguments = ["property", "--matching", matching] + arguments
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
