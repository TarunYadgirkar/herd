import Foundation
import HerdMCPKit

struct MCPSnapshot: Sendable {
    let system: SystemSnapshot
    let groups: [AppGroup]
    let ledger: ActivityLedger
    let processCount: Int
}

struct MCPToolError: Error, Equatable {
    let message: String

    init(_ message: String) { self.message = message }
}

enum MCPFormat {
    private static let megabyte = 1_048_576.0
    private static let gigabyte = 1_073_741_824.0
    private static let maxCommandLength = 300
    private static let secretWords = ["token", "secret", "password", "passwd", "key", "auth", "credential", "bearer", "cookie", "session"]
    private static let headerFlags: Set<String> = ["-H", "--header", "-u", "--user"]
    private static let redacted = "[hidden]"
    // What a name-based check can't see: logins inside URLs, well-known token shapes, and auth headers.
    nonisolated(unsafe) private static let secretShapes: [(pattern: Regex<Substring>, replacement: String)] = [
        (/:\/\/[^\/@\s:]+:[^\/@\s]+@/, "://\(redacted)@"),
        (/\b(?:sk-|ghp_|gho_|github_pat_|xox[abp]-|AKIA|eyJ)[A-Za-z0-9_\-.]{8,}/, redacted),
        (/(?i)\b(?:authorization|cookie|x-api-key)\s*[:=]\s*\S.*/, redacted),
    ]

    static func round(_ value: Double, places: Int = 1) -> JSONValue {
        guard value.isFinite else { return .null }
        let scale = pow(10, Double(places))
        return .number((value * scale).rounded() / scale)
    }

    static func megabytes(_ bytes: UInt64) -> JSONValue { round(Double(bytes) / megabyte) }
    static func gigabytes(_ bytes: UInt64) -> JSONValue { round(Double(bytes) / gigabyte, places: 2) }
    static func kilobytesPerSecond(_ bytesPerSecond: Double) -> JSONValue { round(bytesPerSecond / 1024) }
    static func minutes(_ seconds: TimeInterval?) -> JSONValue { seconds.map { .number(($0 / 60).rounded()) } ?? .null }
    static func optional(_ value: Double?, places: Int = 1) -> JSONValue { value.map { round($0, places: places) } ?? .null }
    static func text(_ value: String?) -> JSONValue { value.map(JSONValue.string) ?? .null }
    static func time(_ date: Date?) -> JSONValue { date.map { .string($0.formatted(.iso8601)) } ?? .null }

    // Command lines carry API keys and passwords often enough that they are stripped before leaving the Mac for an assistant.
    static func command(_ arguments: [String]) -> String {
        var hidesNext = false
        let words = arguments.filter { !$0.isEmpty }.map { argument -> String in
            if hidesNext {
                hidesNext = false
                return redacted
            }
            if headerFlags.contains(argument) {
                hidesNext = true
                return argument
            }
            guard isSecretName(argument) else { return scrub(argument) }
            if let equals = argument.firstIndex(of: "=") { return argument[...equals] + redacted }
            if argument.hasPrefix("-") { hidesNext = true }
            return argument
        }
        let joined = words.joined(separator: " ")
        return joined.count > maxCommandLength ? joined.prefix(maxCommandLength) + "…" : joined
    }

    private static func scrub(_ argument: String) -> String {
        secretShapes.reduce(argument) { text, shape in text.replacing(shape.pattern, with: shape.replacement) }
    }

    private static func isSecretName(_ argument: String) -> Bool {
        let name = (argument.split(separator: "=", maxSplits: 1).first.map(String.init) ?? argument).lowercased()
        guard argument.contains("=") || argument.hasPrefix("-") else { return false }
        return secretWords.contains { name.contains($0) }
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

    static func app(_ group: AppGroup) -> JSONValue {
        let metrics = group.metrics
        var fields: [String: JSONValue] = [
            "id": .string(group.id),
            "name": .string(group.name),
            "kind": .string(MCPFormat.kind(group.kind)),
            "cpu_percent": MCPFormat.round(metrics.cpu),
            "memory_mb": MCPFormat.megabytes(metrics.memory),
            "power_watts": MCPFormat.round(metrics.energy, places: 2),
            "network_kb_per_s": MCPFormat.kilobytesPerSecond(metrics.network),
            "disk_kb_per_s": MCPFormat.kilobytesPerSecond(metrics.disk),
            "processes": .number(Double(group.processes.count)),
        ]
        if let project = group.project { fields["project_folder"] = .string(ScriptLabel.abbreviate(project)) }
        if group.isSuspended { fields["paused"] = true }
        return .object(fields)
    }

    static func process(_ member: GroupedProcess, app: String? = nil) -> JSONValue {
        let sample = member.sample
        var fields: [String: JSONValue] = [
            "pid": .number(Double(sample.pid)),
            "name": .string(sample.name),
            "title": .string(member.title),
            "cpu_percent": MCPFormat.round(sample.cpuPercent),
            "memory_mb": MCPFormat.megabytes(sample.memoryBytes),
            "power_watts": MCPFormat.round(sample.energyWatts, places: 2),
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

    private static func value(_ metrics: Metrics, for key: String) -> Double {
        switch key {
        case "memory": Double(metrics.memory)
        case "energy": metrics.energy
        case "network": metrics.network
        case "disk": metrics.disk
        default: metrics.cpu
        }
    }

    static func ranked(_ groups: [AppGroup], by key: String, limit: Int) -> [AppGroup] {
        Array(groups.sorted { value($0.metrics, for: key) > value($1.metrics, for: key) }.prefix(limit))
    }

    private static func leaderList(_ groups: [AppGroup], by key: String, field: String, format: (Metrics) -> JSONValue) -> JSONValue {
        .array(ranked(groups, by: key, limit: leaders).map { ["name": .string($0.name), field: format($0.metrics)] })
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
            "top_cpu": leaderList(snapshot.groups, by: "cpu", field: "cpu_percent") { MCPFormat.round($0.cpu) },
            "top_memory": leaderList(snapshot.groups, by: "memory", field: "memory_mb") { MCPFormat.megabytes($0.memory) },
            "top_power": leaderList(snapshot.groups, by: "energy", field: "power_watts") { MCPFormat.round($0.energy, places: 2) },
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
            "top_power": leaderList(snapshot.groups, by: "energy", field: "power_watts") { MCPFormat.round($0.energy, places: 2) },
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
        return ["sorted_by": .string(key), "apps": .array(ranked(snapshot.groups, by: key, limit: limit(arguments)).map(app))]
    }

    // An id or exact name wins; otherwise the text has to pick out exactly one app, so a vague name never quits the wrong thing.
    static func resolve(_ name: String, in groups: [AppGroup]) throws -> AppGroup {
        let wanted = name.trimmingCharacters(in: .whitespaces).lowercased()
        guard !wanted.isEmpty else { throw MCPToolError("Give the app's name.") }
        if let exact = groups.first(where: { $0.id == name }) { return exact }
        let named = groups.filter { $0.name.lowercased() == wanted }
        let matches = named.isEmpty ? groups.filter { $0.name.lowercased().contains(wanted) } : named
        if matches.count == 1 { return matches[0] }
        guard !matches.isEmpty else { throw MCPToolError("No running app matches \"\(name)\". Call top_apps to see what is running.") }
        let choices = matches.prefix(8).map { "\($0.name) (id \($0.id))" }.joined(separator: ", ")
        throw MCPToolError("\"\(name)\" matches more than one app: \(choices). Use the id.")
    }

    static func resolveApp(_ arguments: JSONValue, in groups: [AppGroup]) throws -> AppGroup {
        guard let name = arguments["app"]?.string else { throw MCPToolError("Give the app's name in \"app\".") }
        return try resolve(name, in: groups)
    }

    static func appDetails(_ snapshot: MCPSnapshot, arguments: JSONValue) throws -> JSONValue {
        let group = try resolveApp(arguments, in: snapshot.groups)
        let members = group.processes.sorted { $0.sample.memoryBytes > $1.sample.memoryBytes }
        return [
            "app": app(group),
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
        var found: [JSONValue] = []
        for group in snapshot.groups {
            for member in group.processes where matches(member, query: query, holders: holders?.pids, pid: pid) {
                found.append(process(member, app: group.name))
            }
        }
        let limit = limit(arguments)
        var result: [String: JSONValue] = ["matches": .number(Double(found.count)), "processes": .array(Array(found.prefix(limit)))]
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
        // Searching the hidden text as well would let a caller guess a secret one character at a time.
        let haystack = [sample.name, member.title, MCPFormat.command(sample.arguments), sample.workingDirectory ?? ""]
        return haystack.contains { $0.lowercased().contains(query) }
    }
}
