import Foundation
import os

// A phone or watch can't be asked for its charge over the network, so it tells Herd instead:
// a Shortcuts automation opens /battery?key=…&name=iPhone&level=83 on this Mac over Tailscale.
struct BatteryReport: Sendable, Equatable {
    static let path = "/battery"
    private static let maxNameLength = 40
    private static let method = "GET"
    private static let truthy: Set<String> = ["1", "true", "yes"]
    // Shortcuts sends the device's model name ("iPhone", "Apple Watch", "iPad"), so kinds match on a word inside it.
    private static let kinds: [(word: String, kind: DeviceBattery.Kind, name: String)] = [
        ("watch", .watch, "Apple Watch"), ("ipad", .tablet, "iPad"), ("tablet", .tablet, "Tablet"), ("mac", .other, "Mac"),
    ]
    private static let defaultName = "iPhone"

    let name: String
    let percent: Double
    let isCharging: Bool
    let kind: DeviceBattery.Kind

    static func isReport(_ request: String) -> Bool {
        RemoteHTTP.isGet(request, path: path)
    }

    // The address the owner pastes into Shortcuts, which adds the battery level on the end.
    static func address(host: String, key: String) -> String? {
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = Int(RemoteNetwork.port)
        components.path = path
        components.queryItems = [
            URLQueryItem(name: RemoteKey.queryName, value: key),
            URLQueryItem(name: "name", value: defaultName),
            URLQueryItem(name: "level", value: ""),
        ]
        return components.string
    }

    static func parse(request: String) -> BatteryReport? {
        guard let line = request.split(separator: "\r\n", omittingEmptySubsequences: false).first else { return nil }
        let parts = line.split(separator: " ")
        guard parts.count == 3, parts[0] == method,
              let components = URLComponents(string: String(parts[1])), components.path == path else { return nil }
        let query = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        let name = String(String.UnicodeScalarView((query["name"] ?? "").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
            .trimmingCharacters(in: .whitespaces)
        let model = (query["kind"] ?? "").trimmingCharacters(in: .whitespaces)
        // A device can be named with punctuation alone ("..."), which says nothing in a list, so its model stands in.
        let hasWords = name.contains { $0.isLetter || $0.isNumber }
        let givenName = hasWords || model.isEmpty ? name : model
        let known = kinds.first { model.lowercased().contains($0.word) }
        // Every device starts from the same copied address, so a watch or tablet can still carry the phone's name.
        let shownName = givenName == defaultName ? known?.name ?? givenName : givenName
        guard !shownName.isEmpty, shownName.count <= maxNameLength,
              let level = query["level"].flatMap(Double.init), (0...100).contains(level) else { return nil }
        return BatteryReport(
            name: shownName,
            percent: level,
            isCharging: truthy.contains((query["charging"] ?? "").lowercased()),
            kind: known?.kind ?? .phone
        )
    }
}

final class ReportedBatteries: Sendable {
    static let shared = ReportedBatteries()
    static let enabledKey = "acceptBatteryReports"
    static let maxDevices = 12
    // A device that stops reporting is probably off or out of reach, and a day-old charge would mislead.
    static let expiry: TimeInterval = 86_400

    private struct Entry {
        let report: BatteryReport
        let date: Date
    }

    private let state = OSAllocatedUnfairLock(initialState: [String: Entry]())

    func record(_ report: BatteryReport, at date: Date = Date()) -> Bool {
        state.withLock { entries in
            entries = entries.filter { date.timeIntervalSince($0.value.date) < Self.expiry }
            // A phone and a watch can share a name. The sidebar saves this key, so a phone keeps the plain one it always had.
            let name = report.name.lowercased()
            let key = report.kind == .phone ? name : "\(report.kind).\(name)"
            guard entries[key] != nil || entries.count < Self.maxDevices else { return false }
            entries[key] = Entry(report: report, date: date)
            return true
        }
    }

    func devices(at now: Date = Date()) -> [DeviceBattery] {
        let entries = state.withLock { $0 }
        return entries
            .filter { now.timeIntervalSince($0.value.date) < Self.expiry }
            .map { key, entry in
                DeviceBattery(
                    id: "reported.\(key)",
                    name: entry.report.name,
                    kind: entry.report.kind,
                    cells: [DeviceBattery.Cell(label: nil, percent: entry.report.percent, isCharging: entry.report.isCharging)],
                    details: [DeviceBattery.Detail(label: "Connection", value: "Reported over Tailscale")],
                    reportedAt: entry.date
                )
            }
            .sorted { $0.id < $1.id }
    }
}
