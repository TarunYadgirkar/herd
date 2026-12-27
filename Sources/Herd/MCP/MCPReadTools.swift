import Foundation
import HerdMCPKit

struct MCPSnapshot: Sendable {
    let system: SystemSnapshot
    let groups: [AppGroup]
    let ledger: ActivityLedger
    let processCount: Int
    var measuresNetwork = true
}

extension MCPSnapshot {
    // The first frame has nothing to compare its counters with, so its rates are all 0 and a busy Mac would sound idle.
    init?(_ frame: Frame, ledger: ActivityLedger) {
        guard frame.elapsed != nil else { return nil }
        self.init(system: frame.system, groups: frame.groups, ledger: ledger, processCount: frame.processCount, measuresNetwork: frame.measuresNetwork)
    }
}

struct MCPToolError: Error, Equatable {
    let message: String

    init(_ message: String) { self.message = message }
}

enum MCPFormat {
    private static let megabyte = 1_048_576.0
    private static let gigabyte = 1_073_741_824.0
    private static let maxCommandLength = 300

    static func round(_ value: Double, places: Int = 1) -> JSONValue {
        guard value.isFinite else { return .null }
        let scale = pow(10, Double(places))
        return .number((value * scale).rounded() / scale)
    }

    static func megabytes(_ bytes: UInt64) -> JSONValue { megabytes(Double(bytes)) }
    static func megabytes(_ bytes: Double) -> JSONValue { round(bytes / megabyte) }
    static func gigabytes(_ bytes: UInt64) -> JSONValue { round(Double(bytes) / gigabyte, places: 2) }
    static func kilobytesPerSecond(_ bytesPerSecond: Double) -> JSONValue { round(bytesPerSecond / 1024) }
    static func minutes(_ seconds: TimeInterval?) -> JSONValue { seconds.map { .number(($0 / 60).rounded()) } ?? .null }
    static func optional(_ value: Double?, places: Int = 1) -> JSONValue { value.map { round($0, places: places) } ?? .null }
    static func text(_ value: String?) -> JSONValue { value.map(JSONValue.string) ?? .null }
    static func time(_ date: Date?) -> JSONValue { date.map { .string($0.formatted(.iso8601)) } ?? .null }

    static func command(_ arguments: [String]) -> String {
        let joined = CommandRedactor.redact(arguments).filter { !$0.isEmpty }.joined(separator: " ")
        return joined.count > maxCommandLength ? joined.prefix(maxCommandLength) + "…" : joined
    }

    // A script's title is a piece of its command line, where the flag or address that marks a secret may be missing,
    // so it is made again from the hidden command.
    static func title(_ title: String, of sample: ProcessSample) -> String {
        guard let runtime = Runtime.detect(executableName: sample.name),
              title == ScriptLabel.make(runtime: runtime, arguments: sample.arguments, workingDirectory: sample.workingDirectory).title
        else { return CommandRedactor.redact([title]).joined() }
        let shown = CommandRedactor.redact(sample.arguments)
        return ScriptLabel.make(runtime: runtime, arguments: shown, workingDirectory: sample.workingDirectory).title
    }

    static func title(_ copy: ProcessCopy) -> String {
        title(copy.title, of: copy.members.first { $0.label == copy.title }?.sample ?? copy.root)
    }

    static func pressure(_ pressure: MemoryPressure) -> String {
        switch pressure {
        case .normal: "normal"
        case .warning: "warning"
        case .critical: "critical"
        }
    }

    static func thermal(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "normal"
        case .fair: "warm"
        case .serious: "hot, macOS is slowing the Mac"
        case .critical: "critical, macOS is slowing the Mac hard"
        @unknown default: "unknown"
        }
    }

    static func kind(_ kind: GroupKind) -> String {
        switch kind {
        case .apps: "app"
        case .background: "background"
        case .system: "macOS"
        }
    }
}

enum MCPReadTools {
    private static let leaders = 5
    private static let defaultLimit = 10

    static func limit(_ arguments: JSONValue) -> Int {
        min(max(arguments["limit"]?.int ?? defaultLimit, 1), MCPToolCatalog.maxLimit)
    }

    // With its window closed Herd reads less, and 0 would say that a busy app is idle, so what wasn't read is null.
    static func usage(_ samples: [ProcessSample]) -> [String: JSONValue] {
        let metrics = samples.reduce(Metrics()) { $0 + Metrics($1) }
        let isRead = samples.contains { !$0.isUnavailable }
        return [
            "cpu_percent": isRead ? MCPFormat.round(metrics.cpu) : .null,
            "memory_mb": isRead ? MCPFormat.megabytes(metrics.memory) : .null,
            "power_watts": samples.contains { !$0.lacks(.energy) } ? MCPFormat.round(metrics.energy, places: 2) : .null,
            "disk_kb_per_s": samples.contains { !$0.lacks(.disk) } ? MCPFormat.kilobytesPerSecond(metrics.disk) : .null,
        ]
    }

    static func notMeasured(_ groups: [AppGroup], measuresNetwork: Bool = true) -> JSONValue {
        func count(lacking column: MetricColumn) -> String? {
            let count = groups.lazy.flatMap(\.processes).count { $0.sample.uid != getuid() && $0.sample.lacks(column) }
            return count == 0 ? nil : "\(count) macOS \(count == 1 ? "process" : "processes")"
        }
        var missing = measuresNetwork ? [] : ["network by app"]
        if let unread = count(lacking: .cpu) { missing.append("CPU and memory of \(unread)") }
        var notes = missing.isEmpty ? [] : ["Herd isn't measuring \(missing.joined(separator: " or ")) right now. Opening Herd's window measures it."]
        if let unpowered = count(lacking: .energy) {
            notes.append("Power and disk use of \(unpowered) can't be measured until the user turns on Exact stats in Herd's Settings.")
        }
        guard !notes.isEmpty else { return .null }
        return .string((notes + ["Null means not measured, not zero."]).joined(separator: " "))
    }

    static func app(_ group: AppGroup, measuresNetwork: Bool = true) -> JSONValue {
        var fields = usage(group.processes.map(\.sample))
        fields["id"] = .string(group.id)
        fields["name"] = .string(group.name)
        fields["kind"] = .string(MCPFormat.kind(group.kind))
        fields["network_kb_per_s"] = measuresNetwork ? MCPFormat.kilobytesPerSecond(group.metrics.network) : .null
        fields["processes"] = .number(Double(group.processes.count))
        if let project = group.project { fields["project_folder"] = .string(ScriptLabel.abbreviate(project)) }
        if group.isSuspended { fields["paused"] = true }
        return .object(fields)
    }

    static func process(_ member: GroupedProcess, app: String? = nil) -> JSONValue {
        let sample = member.sample
        let usage = usage([sample])
        var fields: [String: JSONValue] = [
            "pid": .number(Double(sample.pid)),
            "name": .string(sample.name),
            "title": .string(MCPFormat.title(member.title, of: sample)),
            "cpu_percent": usage["cpu_percent"] ?? .null,
            "memory_mb": usage["memory_mb"] ?? .null,
            "power_watts": usage["power_watts"] ?? .null,
            "command": .string(MCPFormat.command(sample.arguments)),
            "started": MCPFormat.time(sample.startTime),
        ]
        if let app { fields["app"] = .string(app) }
        if !sample.listeningPorts.isEmpty { fields["ports"] = .array(sample.listeningPorts.map { .number(Double($0)) }) }
        if let folder = sample.workingDirectory { fields["working_directory"] = .string(ScriptLabel.abbreviate(folder)) }
        if sample.isSuspended { fields["paused"] = true }
        if !sample.sleepAssertions.isEmpty { fields["keeps_mac_awake"] = .array(sample.sleepAssertions.map(JSONValue.string)) }
        return .object(fields)
    }

    static func ranked(_ groups: [AppGroup], by key: String, limit: Int) -> [AppGroup] {
        let column = MetricColumn(rawValue: key) ?? .cpu
        return Array(groups.sorted { $0.reading(column) ?? -1 > $1.reading(column) ?? -1 }.prefix(limit))
    }

    private static func leaderList(_ groups: [AppGroup], by key: String, field: String) -> JSONValue {
        .array(ranked(groups, by: key, limit: leaders).map { ["name": .string($0.name), field: app($0)[field] ?? .null] })
    }

    static func battery(_ info: BatteryInfo?) -> JSONValue {
        guard let info else { return .null }
        return [
            "percent": MCPFormat.round(info.percent, places: 0),
            "charging": .bool(info.isCharging),
            "on_power_adapter": .bool(info.isOnAC),
            "minutes_remaining": info.minutesRemaining.map { .number(Double($0)) } ?? .null,
        ]
    }

    static func systemOverview(_ snapshot: MCPSnapshot, disk: (free: UInt64, total: UInt64)?) -> JSONValue {
        let system = snapshot.system
        var fields: [String: JSONValue] = [
            "cpu_percent_of_whole_mac": MCPFormat.round(system.cpuTotal * 100),
            "cpu_cores": .number(Double(system.perCoreUsage.count)),
            "load_average": .array(system.loadAverage.map { MCPFormat.round($0, places: 2) }),
            "memory": [
                "used_gb": MCPFormat.gigabytes(system.memoryUsed),
                "total_gb": MCPFormat.gigabytes(system.memoryTotal),
                "pressure": .string(MCPFormat.pressure(system.pressure)),
                "swap_used_gb": MCPFormat.gigabytes(system.swapUsed),
                "compressed_gb": MCPFormat.gigabytes(system.compressedMemory),
            ],
            "power_watts": [
                "whole_mac": MCPFormat.optional(system.power?.systemWatts ?? system.sensors?.systemWatts),
                "cpu": MCPFormat.optional(system.power?.cpuWatts),
                "gpu": MCPFormat.optional(system.power?.gpuWatts),
            ],
            "temperature_c": ["cpu": MCPFormat.optional(system.sensors?.cpuCelsius), "gpu": MCPFormat.optional(system.sensors?.gpuCelsius)],
            "thermal_state": .string(MCPFormat.thermal(system.thermal)),
            "fan_rpm": .array((system.sensors?.fans ?? []).map { MCPFormat.round($0.rpm, places: 0) }),
            "battery": battery(system.battery),
            "network_kb_per_s": ["in": MCPFormat.kilobytesPerSecond(system.netInBps), "out": MCPFormat.kilobytesPerSecond(system.netOutBps)],
            "disk_kb_per_s": ["read": MCPFormat.kilobytesPerSecond(system.diskReadBps), "write": MCPFormat.kilobytesPerSecond(system.diskWriteBps)],
            "uptime_hours": MCPFormat.round(system.uptime / 3600),
            "process_count": .number(Double(snapshot.processCount)),
            "top_cpu": leaderList(snapshot.groups, by: "cpu", field: "cpu_percent"),
            "top_memory": leaderList(snapshot.groups, by: "memory", field: "memory_mb"),
            "top_power": leaderList(snapshot.groups, by: "energy", field: "power_watts"),
            "not_measured": notMeasured(snapshot.groups),
        ]
        if let gpu = system.gpuUtilization { fields["gpu_percent"] = MCPFormat.round(gpu * 100) }
        if let disk {
            fields["startup_disk_gb"] = ["free": MCPFormat.gigabytes(disk.free), "total": MCPFormat.gigabytes(disk.total)]
        }
        return .object(fields)
    }

    static func batteryStatus(_ snapshot: MCPSnapshot) -> JSONValue {
        let system = snapshot.system
        var fields: [String: JSONValue] = [
            "has_battery": .bool(system.batteryDetails != nil || system.battery != nil),
            "top_power": leaderList(snapshot.groups, by: "energy", field: "power_watts"),
            "not_measured": notMeasured(snapshot.groups),
            "whole_mac_watts": MCPFormat.optional(system.power?.systemWatts ?? system.sensors?.systemWatts),
            "accessories": .array(system.deviceBatteries.map(accessory)),
        ]
        if let details = system.batteryDetails {
            fields["battery"] = [
                "percent": MCPFormat.round(details.percent, places: 0),
                "charging": .bool(details.isCharging),
                "on_power_adapter": .bool(details.isOnAC),
                "minutes_remaining": details.minutesRemaining.map { .number(Double($0)) } ?? .null,
                // Negative while the battery is powering the Mac, positive while it charges.
                "battery_watts": MCPFormat.optional(details.watts),
                "adapter_watts": MCPFormat.optional(details.adapterWatts),
                "health_percent": MCPFormat.optional(details.healthPercent, places: 0),
                "cycle_count": details.cycleCount.map { .number(Double($0)) } ?? .null,
                "temperature_c": MCPFormat.optional(details.celsius),
                "condition": MCPFormat.text(details.condition),
            ]
        } else {
            fields["battery"] = battery(system.battery)
        }
        return .object(fields)
    }

    private static func accessory(_ device: DeviceBattery) -> JSONValue {
        [
            "name": .string(device.name),
            "kind": .string(String(describing: device.kind)),
            "percent": MCPFormat.optional(device.percent, places: 0),
            "charging": .bool(device.isCharging),
            "parts": .array(device.cells.filter { $0.label != nil }.map {
                ["part": MCPFormat.text($0.label), "percent": MCPFormat.round($0.percent, places: 0), "charging": .bool($0.isCharging)]
            }),
            "reported": MCPFormat.time(device.reportedAt),
        ]
    }

    static func topApps(_ snapshot: MCPSnapshot, arguments: JSONValue) throws -> JSONValue {
        let key = arguments["sort_by"]?.string ?? "cpu"
        guard MCPToolCatalog.sortKeys.contains(key) else {
            throw MCPToolError("sort_by must be one of: \(MCPToolCatalog.sortKeys.joined(separator: ", ")).")
        }
        return [
            "sorted_by": .string(key),
            "apps": .array(ranked(snapshot.groups, by: key, limit: limit(arguments)).map { app($0, measuresNetwork: snapshot.measuresNetwork) }),
            "not_measured": notMeasured(snapshot.groups, measuresNetwork: snapshot.measuresNetwork),
        ]
    }

    // An id or exact name wins. Part of a name, or other capitals, is enough to read about the one app it picks out, but never
    // to act on it: with Codex closed, "Codex" picks out only Codex Computer Use, and "Claude" the claude command.
    static func resolve(_ name: String, in groups: [AppGroup], toAct: Bool = false) throws -> AppGroup {
        let typed = name.trimmingCharacters(in: .whitespaces)
        let wanted = typed.lowercased()
        guard !wanted.isEmpty else { throw MCPToolError("Give the app's name.") }
        if let exact = groups.first(where: { $0.id == name }) { return exact }
        let named = groups.filter { $0.name.lowercased() == wanted }
        let matches = named.isEmpty ? groups.filter { $0.name.lowercased().contains(wanted) } : named
        let isExact = matches.contains { $0.name == typed }
        if matches.count == 1, isExact || !toAct { return matches[0] }
        guard !matches.isEmpty else { throw MCPToolError("No running app matches \"\(name)\". Call top_apps to see what is running.") }
        let choices = matches.prefix(8).map { "\($0.name) (id \($0.id))" }.joined(separator: ", ")
        if toAct, !isExact { throw MCPToolError("No running app is named \"\(name)\". Close matches: \(choices). Use the full name or the id.") }
        throw MCPToolError("\"\(name)\" matches more than one app: \(choices). Use the id.")
    }

    static func resolveApp(_ arguments: JSONValue, in groups: [AppGroup], toAct: Bool = false) throws -> AppGroup {
        guard let name = arguments["app"]?.string else { throw MCPToolError("Give the app's name in \"app\".") }
        return try resolve(name, in: groups, toAct: toAct)
    }

    static func appDetails(_ snapshot: MCPSnapshot, arguments: JSONValue) throws -> JSONValue {
        let group = try resolveApp(arguments, in: snapshot.groups)
        let members = group.processes.sorted { $0.sample.memoryBytes > $1.sample.memoryBytes }
        return [
            "app": app(group, measuresNetwork: snapshot.measuresNetwork),
            "not_measured": notMeasured([group], measuresNetwork: snapshot.measuresNetwork),
            "can_quit": .bool(ProcessActions.canAct(on: group, action: .quit)),
            "can_pause": .bool(ProcessActions.canAct(on: group, action: .suspend)),
            "processes": .array(members.prefix(MCPToolCatalog.maxLimit).map { process($0) }),
        ]
    }

    static func findProcesses(_ snapshot: MCPSnapshot, arguments: JSONValue) throws -> JSONValue {
        let query = arguments["query"]?.string?.lowercased()
        let port = arguments["port"]?.int.flatMap(UInt16.init(exactly:))
        let pid = arguments["pid"]?.int.flatMap(pid_t.init(exactly:))
        guard query?.isEmpty == false || port != nil || pid != nil else { throw MCPToolError("Give a query, a port or a pid.") }
        let holders = port.map { ProcessResources.holders(of: $0, among: snapshot.groups.flatMap { $0.processes.map(\.sample) }) }
        let found = snapshot.groups.flatMap { group in
            group.processes.filter { matches($0, query: query, holders: holders?.pids, pid: pid) }.map { (member: $0, app: group.name) }
        }
        var result: [String: JSONValue] = [
            "matches": .number(Double(found.count)),
            "processes": .array(found.prefix(limit(arguments)).map { process($0.member, app: $0.app) }),
            "not_measured": notMeasured(snapshot.groups),
        ]
        if let holders, holders.pids.isEmpty, holders.unchecked > 0 {
            let processes = holders.unchecked == 1 ? "1 process" : "\(holders.unchecked) processes"
            result["note"] = .string("Herd can't check \(processes) run by macOS or another user, so the port may still be in use.")
        }
        return .object(result)
    }

    private static func matches(_ member: GroupedProcess, query: String?, holders: Set<pid_t>?, pid: pid_t?) -> Bool {
        let sample = member.sample
        if let pid, sample.pid != pid { return false }
        if let holders, !holders.contains(sample.pid) { return false }
        guard let query, !query.isEmpty else { return true }
        func isIn(_ text: String) -> Bool { text.lowercased().contains(query) }
        if isIn(sample.name) || isIn(sample.workingDirectory ?? "") { return true }
        // Hiding secrets is slow, so it is only done where the query might be. What is shown then decides, because a match in
        // the hidden text would let a caller guess a secret one character at a time.
        guard isIn(([member.title] + sample.arguments).filter { !$0.isEmpty }.joined(separator: " ")) else { return false }
        return isIn(MCPFormat.title(member.title, of: sample)) || isIn(MCPFormat.command(sample.arguments))
    }
}
