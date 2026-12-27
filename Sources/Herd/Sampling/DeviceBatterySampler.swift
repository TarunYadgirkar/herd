import Darwin
import Foundation
import IOKit.ps

final class DeviceBatterySampler {
    // Only phones are throttled: a cable session takes seconds, while accessories cost about 0.1 ms and are read every tick to track macOS.
    private static let phoneRefreshNanoseconds: UInt64 = 30_000_000_000

    private let phones = PhoneBatteryReader()
    private var phonesReadAt: UInt64?

    func sample() -> [DeviceBattery] {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        if phonesReadAt.map({ now - $0 >= Self.phoneRefreshNanoseconds }) ?? true {
            phonesReadAt = now
            phones.refresh()
        }
        let wired = phones.latest
        return wired + Self.unplugged(ReportedBatteries.shared.devices(), wired: wired) + AccessoryBatteries.read()
    }

    // A phone on a cable is read directly, which is fresher than its last report.
    // A report that leaves out its kind counts as a phone, so a phone's report is matched by name alone.
    static func unplugged(_ reported: [DeviceBattery], wired: [DeviceBattery]) -> [DeviceBattery] {
        reported.filter { report in !wired.contains { $0.name == report.name && (report.kind == .phone || report.kind == $0.kind) } }
    }
}

enum AccessoryBatteries {
    private typealias CopyByType = @convention(c) (Int32) -> Unmanaged<CFTypeRef>?

    private static let allSources: Int32 = 0
    private static let accessoryType = "Accessory Source"
    private static let caseCategory = "Audio Battery Case"
    private static let categoryKey = "Accessory Category"
    private static let groupKey = "Group Identifier"
    private static let accessoryKey = "Accessory Identifier"
    private static let partsKey = "Combined Parts"
    private static let partKey = "Part Identifier"
    private static let lowWarnKey = "Low Warn Level"

    // IOPSCopyPowerSourcesList leaves accessories out. This is the call `pmset -g accps` makes; IOKit exports it without a header.
    private static let copyByType: CopyByType? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "IOPSCopyPowerSourcesByType")
        .map { unsafeBitCast($0, to: CopyByType.self) }

    static func read() -> [DeviceBattery] {
        guard let info = copyByType?(allSources)?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return [] }
        return parse(list.compactMap { IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any] })
    }

    static func parse(_ sources: [[String: Any]]) -> [DeviceBattery] {
        let accessories = sources.filter {
            $0[kIOPSTypeKey] as? String == accessoryType && $0[kIOPSIsPresentKey] as? Bool != false
        }
        // A charging case is its own power source that shares a group with the earbuds it holds.
        return Dictionary(grouping: accessories, by: groupID)
            .compactMap { id, members in device(id: id, members: members) }
            .sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    private static func groupID(_ source: [String: Any]) -> String {
        source[groupKey] as? String
            ?? source[accessoryKey] as? String
            ?? (source[kIOPSPowerSourceIDKey] as? Int).map(String.init)
            ?? source[kIOPSNameKey] as? String
            ?? ""
    }

    private static func device(id: String, members: [[String: Any]]) -> DeviceBattery? {
        let bodies = members.filter { !isCase($0) }
        let cells = (bodies + members.filter(isCase)).flatMap(cells)
        guard let main = bodies.first ?? members.first, !cells.isEmpty else { return nil }
        return DeviceBattery(
            id: id,
            name: main[kIOPSNameKey] as? String ?? "Accessory",
            kind: kind(main[categoryKey] as? String ?? ""),
            cells: cells,
            details: details(main)
        )
    }

    private static func details(_ source: [String: Any]) -> [DeviceBattery.Detail] {
        let entries: [(String, String?)] = [
            ("Type", source[categoryKey] as? String),
            ("Connection", source[kIOPSTransportTypeKey] as? String),
            ("Low battery warning", (source[lowWarnKey] as? Int).map { "At \($0)%" }),
        ]
        return entries.compactMap { label, value in value.map { DeviceBattery.Detail(label: label, value: $0) } }
    }

    private static func isCase(_ source: [String: Any]) -> Bool {
        source[categoryKey] as? String == caseCategory
    }

    private static func cells(of source: [String: Any]) -> [DeviceBattery.Cell] {
        if isCase(source) { return [cell(source, label: DeviceBattery.caseLabel)].compactMap(\.self) }
        if let parts = source[partsKey] as? [[String: Any]], !parts.isEmpty {
            return parts.compactMap { cell($0, label: $0[partKey] as? String) }
        }
        return [cell(source, label: nil)].compactMap(\.self)
    }

    private static func cell(_ source: [String: Any], label: String?) -> DeviceBattery.Cell? {
        guard let current = source[kIOPSCurrentCapacityKey] as? Int,
              let maximum = source[kIOPSMaxCapacityKey] as? Int, maximum > 0 else { return nil }
        return DeviceBattery.Cell(
            label: label,
            percent: min(Double(current) / Double(maximum) * 100, 100),
            isCharging: source[kIOPSIsChargingKey] as? Bool ?? false
        )
    }

    private static func kind(_ category: String) -> DeviceBattery.Kind {
        let category = category.lowercased()
        let kinds: [(String, DeviceBattery.Kind)] = [
            ("head", .audio), ("audio", .audio), ("speaker", .audio), ("keyboard", .keyboard),
            ("mouse", .mouse), ("trackpad", .trackpad), ("game", .controller), ("watch", .watch),
            ("phone", .phone), ("tablet", .tablet),
        ]
        return kinds.first { category.contains($0.0) }?.1 ?? .other
    }
}
