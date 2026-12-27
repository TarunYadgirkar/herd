import Foundation
import HerdMCPKit

enum MCPReportTools {
    private static let seriesLength = 12
    private static let leaders = 5

    // MARK: Dev projects

    static func devProjects(_ snapshot: MCPSnapshot) -> JSONValue {
        let report = ProjectInsights.report(groups: snapshot.groups, ledger: snapshot.ledger)
        return [
            "projects": .array(report.projects.map(project)),
            "not_in_a_project": .array(report.unowned.map(project)),
            "duplicates": .array(report.duplicates.map { set in
                [
                    "tool": MCPFormat.text(set.copies.first.map(MCPFormat.title)),
                    "total_memory_mb": MCPFormat.megabytes(set.totalMemory),
                    "copies": .array(set.copies.map(copy)),
                ]
            }),
            "orphans": .array(report.loneOrphans.map(copy)),
            "safe_to_stop": .number(Double(report.leftovers.count)),
            "memory_stop_leftovers_would_free_mb": MCPFormat.megabytes(report.reclaimableMemory),
        ]
    }

    private static func project(_ summary: ProjectSummary) -> JSONValue {
        let usage = MCPReadTools.usage(summary.group.processes.map(\.sample))
        return [
            "id": .string(summary.id),
            "name": .string(summary.name),
            "folder": MCPFormat.text(summary.root.map(ScriptLabel.abbreviate)),
            "runtimes": .array(summary.runtimes.map { .string($0.rawValue) }),
            "ports": .array(summary.ports.map { .number(Double($0)) }),
            "cpu_percent": usage["cpu_percent"] ?? .null,
            "memory_mb": usage["memory_mb"] ?? .null,
            "idle_minutes": MCPFormat.minutes(summary.idle),
            "running_since": MCPFormat.time(summary.oldestStart),
            "started_by": .array(summary.launchers.map { .string($0.name) }),
            "pids": .array(summary.group.pids.map { .number(Double($0)) }),
        ]
    }

    private static func copy(_ copy: ProcessCopy) -> JSONValue {
        [
            "tool": .string(MCPFormat.title(copy)),
            "pid": .number(Double(copy.root.pid)),
            "project": MCPFormat.text(copy.projectName),
            "started_by": MCPFormat.text(copy.launcher?.name),
            "memory_mb": MCPReadTools.usage(copy.members.map(\.sample))["memory_mb"] ?? .null,
            "idle_minutes": MCPFormat.minutes(copy.idle),
            "launcher_quit": .bool(copy.isOrphan),
            "safe_to_stop": .bool(copy.isSafeToStop),
            "why": .string(reason(copy)),
        ]
    }

    private static func reason(_ copy: ProcessCopy) -> String {
        if copy.isProtected { return "Part of Herd or macOS, so it is never stopped." }
        if copy.isListening { return "It is waiting for connections, so something may still use it." }
        guard copy.hasLostItsSession else { return "A session may still use it." }
        if copy.hasUnmeasuredConnection { return "It has a network connection Herd wasn't measuring, so it may still be busy." }
        return copy.isSafeToStop ? "The app that started it has quit." : "The app that started it has quit, but it has not been idle for 30 minutes."
    }

    // MARK: Energy

    static func energyToday(usage: [AppUsage], otherHardwareWattHours: Double, limit: Int) -> JSONValue {
        [
            "since": "midnight",
            "total_watt_hours": MCPFormat.round(usage.reduce(otherHardwareWattHours) { $0 + $1.energyWattHours }, places: 2),
            "display_radios_and_other_hardware_watt_hours": MCPFormat.round(otherHardwareWattHours, places: 2),
            "apps": .array(usage.prefix(limit).map { app in
                [
                    "name": .string(app.name),
                    "watt_hours": MCPFormat.round(app.energyWattHours, places: 3),
                    "cpu_minutes": MCPFormat.round(app.cpuSeconds / 60),
                    "network_mb": MCPFormat.megabytes(app.networkBytes),
                    "disk_mb": MCPFormat.megabytes(app.diskBytes),
                    "peak_memory_mb": MCPFormat.megabytes(app.peakMemory),
                    "last_seen": MCPFormat.time(app.lastSeen),
                ]
            }),
            "network_note": "Network by app covers only the time Herd was measuring it. In Light mode that is while Herd's window is open.",
        ]
    }

    // MARK: History

    static func range(_ arguments: JSONValue) throws -> HistoryRange {
        let raw = arguments["range"]?.string ?? HistoryRange.hour.rawValue
        guard let range = HistoryRange(rawValue: raw) else {
            throw MCPToolError("range must be one of: \(MCPToolCatalog.historyRanges.joined(separator: ", ")).")
        }
        return range
    }

    private static let metrics: [(name: String, places: Int, value: @Sendable (SystemPoint) -> Double?)] = [
        ("cpu_percent_of_whole_mac", 1, { $0.cpuTotal * 100 }),
        ("memory_used_gb", 2, { $0.memoryUsed / 1_073_741_824 }),
        ("swap_used_gb", 2, { $0.swapUsed / 1_073_741_824 }),
        ("whole_mac_watts", 1, { $0.systemWatts }),
        ("cpu_temperature_c", 1, { $0.cpuCelsius }),
        ("fan_rpm", 0, { $0.fanRPM }),
        ("battery_percent", 0, { $0.batteryPercent }),
        ("battery_watts", 1, { $0.batteryWatts }),
        ("network_in_kb_per_s", 1, { $0.netIn / 1024 }),
        ("network_out_kb_per_s", 1, { $0.netOut / 1024 }),
        ("disk_read_kb_per_s", 1, { $0.diskRead / 1024 }),
        ("disk_write_kb_per_s", 1, { $0.diskWrite / 1024 }),
    ]

    static func history(points: [SystemPoint], range: HistoryRange) -> JSONValue {
        guard let first = points.first, let last = points.last else {
            return ["range": .string(range.rawValue), "samples": 0, "note": "Herd has no history for this window yet."]
        }
        var summaries: [String: JSONValue] = [:]
        for metric in metrics {
            let values = points.compactMap(metric.value)
            guard let low = values.min(), let high = points.map(\.atPeak).compactMap(metric.value).max() else { continue }
            summaries[metric.name] = [
                "min": MCPFormat.round(low, places: metric.places),
                "average": MCPFormat.round(values.reduce(0, +) / Double(values.count), places: metric.places),
                "max": MCPFormat.round(high, places: metric.places),
                "series": .array(series(values).map { MCPFormat.round($0, places: metric.places) }),
            ]
        }
        return [
            "range": .string(range.rawValue),
            "from": MCPFormat.time(first.date),
            "to": MCPFormat.time(last.date),
            "samples": .number(Double(points.count)),
            "series_note": .string("Each series is up to \(seriesLength) averages, evenly spaced from oldest to newest. "
                + "Over 1h and 24h, max is the highest sample for CPU, network and disk, and the highest short average for the rest."),
            "metrics": .object(summaries),
            "leading_apps": .array(leadingApps(points)),
        ]
    }

    static func series(_ values: [Double]) -> [Double] {
        guard values.count > seriesLength else { return values }
        return (0..<seriesLength).map { bucket in
            let start = bucket * values.count / seriesLength
            let end = max((bucket + 1) * values.count / seriesLength, start + 1)
            let slice = values[start..<end]
            return slice.reduce(0, +) / Double(slice.count)
        }
    }

    private static func leadingApps(_ points: [SystemPoint]) -> [JSONValue] {
        var totals: [String: (name: String, cpu: Double, peakMemory: UInt64, samples: Int)] = [:]
        let sampled = points.compactMap(\.contributors)
        for contributor in sampled.joined() {
            var entry = totals[contributor.id] ?? (contributor.name, 0, 0, 0)
            entry.cpu += contributor.cpu
            entry.peakMemory = max(entry.peakMemory, contributor.memory)
            entry.samples += 1
            totals[contributor.id] = entry
        }
        guard !sampled.isEmpty else { return [] }
        return totals.values
            .sorted { $0.cpu == $1.cpu ? $0.name < $1.name : $0.cpu > $1.cpu }
            .prefix(leaders)
            .map { entry in
                [
                    "name": .string(entry.name),
                    "average_cpu_percent": MCPFormat.round(entry.cpu / Double(sampled.count)),
                    "peak_memory_mb": MCPFormat.megabytes(entry.peakMemory),
                ]
            }
    }

    // MARK: Other Macs

    static func otherMacs(hosts: [String], macs: [String: RemoteMac], now: Date = Date()) -> JSONValue {
        guard !hosts.isEmpty else {
            return ["macs": [], "note": "No other Macs are set up. The user adds them in Herd's Settings under Other devices."]
        }
        return ["macs": .array(hosts.map { remoteMac(host: $0, mac: macs[$0], now: now) })]
    }

    private static func remoteMac(host: String, mac: RemoteMac?, now: Date) -> JSONValue {
        var fields: [String: JSONValue] = ["host": .string(host), "online": .bool(mac?.isOnline(at: now) ?? false)]
        if mac?.needsKey == true { fields["problem"] = "Herd has no key saved for this Mac." }
        if let failure = mac?.failure { fields["problem"] = .string(failure) }
        fields["last_seen"] = MCPFormat.time(mac?.lastSeen)
        guard let stats = mac?.stats else { return .object(fields) }
        fields["name"] = .string(stats.name)
        fields["cpu_percent_of_whole_mac"] = MCPFormat.round(stats.cpuPercent)
        fields["memory"] = ["used_gb": MCPFormat.gigabytes(stats.memoryUsed), "total_gb": MCPFormat.gigabytes(stats.memoryTotal)]
        fields["battery"] = [
            "percent": MCPFormat.optional(stats.batteryPercent, places: 0),
            "charging": stats.isCharging.map(JSONValue.bool) ?? .null,
            "on_power_adapter": stats.isOnAC.map(JSONValue.bool) ?? .null,
            "health_percent": MCPFormat.optional(stats.batteryHealthPercent, places: 0),
        ]
        fields["cpu_temperature_c"] = MCPFormat.optional(stats.cpuCelsius)
        fields["whole_mac_watts"] = MCPFormat.optional(stats.systemWatts)
        fields["disk_free_gb"] = stats.diskFree.map(MCPFormat.gigabytes) ?? .null
        fields["uptime_hours"] = MCPFormat.round(stats.uptime / 3600)
        return .object(fields)
    }

    // MARK: Alerts

    static func recentAlerts(_ records: [AlertRecord], limit: Int) -> JSONValue {
        [
            "alerts_on": .bool(AlertSettings.isEnabled),
            "cpu_alert": [
                "above_percent": MCPFormat.round(AlertSettings.cpuThreshold, places: 0),
                "for_minutes": MCPFormat.round(AlertSettings.cpuMinutes, places: 0),
            ],
            "alerts": .array(records.suffix(limit).reversed().map(alert)),
            "note": "Kept since Herd opened. An app the user said not to alert about is left out.",
        ]
    }

    static func alertKind(_ key: String) -> String {
        switch key.split(separator: ":", maxSplits: 1).first {
        case "cpu": "high_cpu"
        case "memory": "memory_growth"
        case "pressure": "memory_pressure"
        case "heat": "heat"
        default: "other"
        }
    }

    private static func alert(_ record: AlertRecord) -> JSONValue {
        [
            "kind": .string(alertKind(record.key)),
            "at": MCPFormat.time(record.date),
            "title": .string(record.title),
            "detail": .string(record.body),
            "app": MCPFormat.text(record.appName),
            "app_id": MCPFormat.text(record.appID),
        ]
    }
}
