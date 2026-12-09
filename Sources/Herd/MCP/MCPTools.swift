import Foundation
import HerdMCPKit
import os

enum MCPSettings {
    static let enabledKey = "mcpEnabled"
    static let actionsKey = "mcpAllowsActions"

    static var isEnabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    static var allowsActions: Bool { UserDefaults.standard.object(forKey: actionsKey) as? Bool ?? true }
}

enum MCPActionTools {
    private static func finish(_ outcome: ActionOutcome, _ action: ProcessAction, name: String) throws -> JSONValue {
        let message = outcome.message(for: action, name: name)
        guard outcome.succeeded > 0 else { throw MCPToolError(message) }
        return ["done": true, "message": .string(message)]
    }

    @MainActor
    static func act(_ action: ProcessAction, arguments: JSONValue, snapshot: MCPSnapshot) throws -> JSONValue {
        let group = try MCPReadTools.resolveApp(arguments, in: snapshot.groups)
        guard ProcessActions.canAct(on: group, action: action) else { throw MCPToolError(ActionController.refusal(action, group)) }
        return try finish(ProcessActions.perform(action, on: group), action, name: group.name)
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
        guard !ProcessActions.isProtected(sample, for: action) else {
            throw MCPToolError("\(sample.name) keeps macOS running, so Herd won't \(action.title.lowercased()) it.")
        }
        return try finish(ProcessActions.perform(action, on: sample), action, name: "\(sample.name) (\(pid))")
    }

    static func stopLeftovers(snapshot: MCPSnapshot) throws -> JSONValue {
        let leftovers = ProjectInsights.report(groups: snapshot.groups, ledger: snapshot.ledger).leftovers
        guard !leftovers.isEmpty else { return ["done": true, "stopped": [], "message": "Nothing is idle or orphaned right now."] }
        let title = leftovers.count == 1 ? "1 leftover" : "\(leftovers.count) leftovers"
        var result = try finish(ProcessActions.perform(.quit, on: leftovers.flatMap(\.members).map(\.sample)), .quit, name: title)
        if case .object(var fields) = result {
            fields["stopped"] = .array(leftovers.map { ["tool": .string($0.title), "pid": .number(Double($0.root.pid))] })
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

    func respond(to request: ToolRequest) async -> ToolResponse {
        guard let tool = MCPToolCatalog.tool(named: request.tool) else { return ToolResponse(text: "Herd has no tool named \(request.tool).", isError: true) }
        if tool.effect != .read {
            guard MCPSettings.allowsActions else { return ToolResponse(text: Self.actionsOff, isError: true) }
            Self.log.notice("Assistant called \(tool.name, privacy: .public)")
        }
        guard let snapshot = await snapshot() else { return ToolResponse(text: "Herd is still taking its first reading. Try again in a moment.", isError: true) }
        do {
            let result = try run(tool.name, arguments: request.arguments, snapshot: snapshot)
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

    private typealias Handler = (MCPTools, JSONValue, MCPSnapshot) throws -> JSONValue

    private static let handlers: [String: Handler] = [
        "system_overview": { _, _, snapshot in MCPReadTools.systemOverview(snapshot, disk: RemoteStats.startupDisk()) },
        "battery_status": { _, _, snapshot in MCPReadTools.batteryStatus(snapshot) },
        "top_apps": { _, arguments, snapshot in try MCPReadTools.topApps(snapshot, arguments: arguments) },
        "get_app": { _, arguments, snapshot in try MCPReadTools.appDetails(snapshot, arguments: arguments) },
        "find_processes": { _, arguments, snapshot in try MCPReadTools.findProcesses(snapshot, arguments: arguments) },
        "dev_projects": { _, _, snapshot in MCPReportTools.devProjects(snapshot) },
        "energy_today": { tools, arguments, _ in
            MCPReportTools.energyToday(
                usage: tools.store.archive.appUsageToday,
                otherHardwareWattHours: tools.store.archive.otherHardwareWattHoursToday,
                limit: MCPReadTools.limit(arguments)
            )
        },
        "history": { tools, arguments, _ in
            let range = try MCPReportTools.range(arguments)
            return MCPReportTools.history(points: tools.store.archive.points(in: range), range: range)
        },
        "other_macs": { tools, _, _ in MCPReportTools.otherMacs(hosts: tools.remote.hosts, macs: tools.remote.macs) },
        "quit_app": { _, arguments, snapshot in
            try MCPActionTools.act(MCPActionTools.quitAction(arguments), arguments: arguments, snapshot: snapshot)
        },
        "pause_app": { _, arguments, snapshot in try MCPActionTools.act(.suspend, arguments: arguments, snapshot: snapshot) },
        "resume_app": { _, arguments, snapshot in try MCPActionTools.act(.resume, arguments: arguments, snapshot: snapshot) },
        "stop_process": { _, arguments, snapshot in try MCPActionTools.stopProcess(arguments: arguments, snapshot: snapshot) },
        "stop_leftovers": { _, _, snapshot in try MCPActionTools.stopLeftovers(snapshot: snapshot) },
    ]

    static var handledTools: Set<String> { Set(handlers.keys) }

    private func run(_ name: String, arguments: JSONValue, snapshot: MCPSnapshot) throws -> JSONValue {
        guard let handler = Self.handlers[name] else { throw MCPToolError("Herd has no tool named \(name).") }
        return try handler(self, arguments, snapshot)
    }
}
