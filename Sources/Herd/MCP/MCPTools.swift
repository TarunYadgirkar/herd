import Foundation
import HerdMCPKit
import os

enum MCPSettings {
    static let enabledKey = "mcpEnabled"
    static let actionsKey = "mcpAllowsActions"

    static var isEnabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    // Process names and command lines reach the assistant as text anyone on the Mac can write,
    // so stopping things stays off until the user turns it on.
    static var allowsActions: Bool { UserDefaults.standard.bool(forKey: actionsKey) }
}

enum MCPActionTools {
    private static func finish(_ outcome: ActionOutcome, _ action: ProcessAction, name: String) throws -> JSONValue {
        let message = outcome.message(for: action, name: name)
        guard outcome.succeeded > 0 else { throw MCPToolError(message) }
        return ["done": true, "message": .string(message)]
    }

    @MainActor
    static func act(_ action: ProcessAction, arguments: JSONValue, snapshot: MCPSnapshot, caller: pid_t? = nil) throws -> JSONValue {
        let group = try MCPReadTools.resolveApp(arguments, in: snapshot.groups, toAct: true)
        try checkTarget(group, action: action, caller: caller)
        guard ProcessActions.canAct(on: group, action: action) else { throw MCPToolError(ActionController.refusal(action, group)) }
        return try finish(ProcessActions.perform(action, on: group), action, name: group.name)
    }

    // Quitting an app goes through AppKit rather than a signal, which skips the per-process checks, so they are made here.
    static func checkTarget(_ group: AppGroup, action: ProcessAction, caller: pid_t?, selfPid: pid_t = getpid()) throws {
        let pids = Set(group.pids)
        guard !pids.contains(selfPid) else { throw MCPToolError("Herd won't \(action.title.lowercased()) itself.") }
        if let main = group.processes.first(where: { $0.sample.pid == group.mainPid })?.sample, ProcessActions.isProtected(main, for: action) {
            throw MCPToolError("\(group.name) keeps macOS running, so Herd won't \(action.title.lowercased()) it.")
        }
        // A paused assistant could never ask for the resume.
        if action == .suspend, let caller, !pids.isDisjoint(with: ancestors(of: caller)) {
            throw MCPToolError("\(group.name) is running this assistant, so pausing it would leave nothing to resume it.")
        }
    }

    // Asked of macOS each time, because the caller has often started since the last sample. The responsible app still
    // leads back to a terminal after the shell in between has exited.
    static func liveParents(of pid: pid_t) -> [pid_t] {
        [KernelProcessList.process(pid)?.ppid, ProcessIntrospection.responsiblePid(pid)].compactMap(\.self)
    }

    static func ancestors(of pid: pid_t, parents: (pid_t) -> [pid_t] = liveParents) -> Set<pid_t> {
        var chain: Set<pid_t> = []
        var pending = [pid]
        while let next = pending.popLast() {
            if next > 1, chain.insert(next).inserted { pending += parents(next) }
        }
        return chain
    }

    static func quitAction(_ arguments: JSONValue) -> ProcessAction {
        arguments["force"]?.bool == true ? .forceQuit : .quit
    }

    static func stopProcess(arguments: JSONValue, snapshot: MCPSnapshot) throws -> JSONValue {
        guard let pid = arguments["pid"]?.int.flatMap(pid_t.init(exactly:)) else { throw MCPToolError("Give the process id in \"pid\".") }
        guard let sample = snapshot.groups.lazy.flatMap(\.processes).first(where: { $0.sample.pid == pid })?.sample else {
            throw MCPToolError("No running process has pid \(pid). It may have already exited.")
        }
        let action = quitAction(arguments)
        // Without a start time there is no telling this pid from a newer process that was handed the same number.
        guard sample.startTime != nil else { throw MCPToolError("Herd can't confirm \(sample.name) (\(pid)) is still the same process, so it left it alone.") }
        guard !ProcessActions.isProtected(sample, for: action) else {
            throw MCPToolError("\(sample.name) keeps macOS running, so Herd won't \(action.title.lowercased()) it.")
        }
        return try finish(ProcessActions.perform(action, on: sample), action, name: "\(sample.name) (\(pid))")
    }

    static func stopLeftovers(snapshot: MCPSnapshot) throws -> JSONValue {
        let leftovers = ProjectInsights.report(groups: snapshot.groups, ledger: snapshot.ledger).leftovers
        guard !leftovers.isEmpty else { return ["done": true, "stopped": [], "message": "Nothing is safe to stop right now."] }
        let title = leftovers.count == 1 ? "1 leftover" : "\(leftovers.count) leftovers"
        var result = try finish(ProcessActions.perform(.quit, on: leftovers.flatMap(\.members).map(\.sample)), .quit, name: title)
        if case .object(var fields) = result {
            fields["stopped"] = .array(leftovers.map { ["tool": .string(MCPFormat.title($0)), "pid": .number(Double($0.root.pid))] })
            result = .object(fields)
        }
        return result
    }
}

@MainActor
final class MCPTools {
    private static let log = Logger(subsystem: "com.tarunyadgirkar.herd", category: "mcp")
    private static let firstFramePolls = 20
    private static let firstFramePoll = Duration.milliseconds(250)
    private static let actionsOff = "Actions are turned off. The user can allow them in Herd's Settings under Assistants."

    private let store: MonitorStore
    private let remote: RemoteMonitor

    init(store: MonitorStore, remote: RemoteMonitor) {
        self.store = store
        self.remote = remote
    }

    func respond(to request: ToolRequest, caller: pid_t? = nil) async -> ToolResponse {
        // A connection opened before the user turned assistants off stays open, so the setting is checked on every call.
        guard MCPSettings.isEnabled else { return ToolResponse(text: "Assistants are turned off in Herd's Settings.", isError: true) }
        guard let tool = MCPToolCatalog.tool(named: request.tool) else { return ToolResponse(text: "Herd has no tool named \(request.tool).", isError: true) }
        if tool.effect != .read {
            guard MCPSettings.allowsActions else { return ToolResponse(text: Self.actionsOff, isError: true) }
            Self.log.notice("Assistant called \(tool.name, privacy: .public)")
        }
        guard let snapshot = await snapshot() else { return ToolResponse(text: "Herd is still taking its first reading. Try again in a moment.", isError: true) }
        do {
            let result = try run(tool.name, arguments: request.arguments, snapshot: snapshot, caller: caller)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return ToolResponse(text: String(decoding: try encoder.encode(result), as: UTF8.self))
        } catch let error as MCPToolError {
            return ToolResponse(text: error.message, isError: true)
        } catch {
            return ToolResponse(text: "Herd couldn't answer: \(error.localizedDescription)", isError: true)
        }
    }

    // Herd may have been opened by this very call, before its first sample exists.
    private func snapshot() async -> MCPSnapshot? {
        for _ in 0..<Self.firstFramePolls {
            if let snapshot = store.mcpSnapshot { return snapshot }
            try? await Task.sleep(for: Self.firstFramePoll)
        }
        return store.mcpSnapshot
    }

    private typealias Handler = (MCPTools, JSONValue, MCPSnapshot, pid_t?) throws -> JSONValue

    private static let handlers: [String: Handler] = [
        "system_overview": { _, _, snapshot, _ in MCPReadTools.systemOverview(snapshot, disk: RemoteStats.startupDisk()) },
        "battery_status": { _, _, snapshot, _ in MCPReadTools.batteryStatus(snapshot) },
        "top_apps": { _, arguments, snapshot, _ in try MCPReadTools.topApps(snapshot, arguments: arguments) },
        "get_app": { _, arguments, snapshot, _ in try MCPReadTools.appDetails(snapshot, arguments: arguments) },
        "find_processes": { _, arguments, snapshot, _ in try MCPReadTools.findProcesses(snapshot, arguments: arguments) },
        "dev_projects": { _, _, snapshot, _ in MCPReportTools.devProjects(snapshot) },
        "energy_today": { tools, arguments, _, _ in
            MCPReportTools.energyToday(
                usage: tools.store.archive.appUsageToday,
                otherHardwareWattHours: tools.store.archive.otherHardwareWattHoursToday,
                limit: MCPReadTools.limit(arguments)
            )
        },
        "history": { tools, arguments, _, _ in
            let range = try MCPReportTools.range(arguments)
            return MCPReportTools.history(points: tools.store.archive.points(in: range), range: range)
        },
        "other_macs": { tools, _, _, _ in MCPReportTools.otherMacs(hosts: tools.remote.hosts, macs: tools.remote.macs) },
        "recent_alerts": { tools, arguments, _, _ in
            MCPReportTools.recentAlerts(tools.store.alerts.recent, limit: MCPReadTools.limit(arguments))
        },
        "quit_app": { _, arguments, snapshot, caller in
            try MCPActionTools.act(MCPActionTools.quitAction(arguments), arguments: arguments, snapshot: snapshot, caller: caller)
        },
        "pause_app": { _, arguments, snapshot, caller in try MCPActionTools.act(.suspend, arguments: arguments, snapshot: snapshot, caller: caller) },
        "resume_app": { _, arguments, snapshot, caller in try MCPActionTools.act(.resume, arguments: arguments, snapshot: snapshot, caller: caller) },
        "stop_process": { _, arguments, snapshot, _ in try MCPActionTools.stopProcess(arguments: arguments, snapshot: snapshot) },
        "stop_leftovers": { _, _, snapshot, _ in try MCPActionTools.stopLeftovers(snapshot: snapshot) },
    ]

    static var handledTools: Set<String> { Set(handlers.keys) }

    private func run(_ name: String, arguments: JSONValue, snapshot: MCPSnapshot, caller: pid_t?) throws -> JSONValue {
        guard let handler = Self.handlers[name] else { throw MCPToolError("Herd has no tool named \(name).") }
        return try handler(self, arguments, snapshot, caller)
    }
}
