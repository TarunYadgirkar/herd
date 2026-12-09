import Darwin
import Foundation
import HerdMCPKit
import Testing
@testable import Herd

private func proc(
    _ pid: pid_t, name: String = "node", arguments: [String] = ["node"], cpu: Double = 0, memory: UInt64 = 10_485_760,
    ports: [UInt16] = [], start: Date? = Date(timeIntervalSince1970: 1)
) -> ProcessSample {
    var sample = ProcessSample(
        id: "\(pid)@1", pid: pid, ppid: 50, responsiblePid: 50, uid: getuid(), name: name, path: "/usr/local/bin/\(name)",
        arguments: arguments, startTime: start, cpuPercent: cpu, memoryBytes: memory, energyWatts: cpu / 100, diskReadBps: 0, diskWriteBps: 0,
        netInBps: 0, netOutBps: 0, gpuPercent: 0, threads: 1, isApproximate: false, isSuspended: false
    )
    sample.listeningPorts = ports
    return sample
}

private func group(_ name: String, bundle: String? = nil, _ samples: [ProcessSample]) -> AppGroup {
    let processes = samples.map { GroupedProcess(sample: $0, title: $0.name, subtitle: nil) }
    return AppGroup(
        id: "id:\(name)", name: name, kind: bundle == nil ? .background : .apps, bundlePath: bundle, runtime: nil,
        mainPid: nil, processes: processes, metrics: processes.reduce(Metrics()) { $0 + Metrics($1.sample) }, project: nil
    )
}

private func snapshot(_ groups: [AppGroup]) -> MCPSnapshot {
    var system = SystemSnapshot()
    system.cpuUser = 0.25
    system.memoryTotal = 17_179_869_184
    system.memoryUsed = 8_589_934_592
    system.battery = BatteryInfo(percent: 82, isCharging: true, isOnAC: true, minutesRemaining: 76)
    return MCPSnapshot(system: system, groups: groups, ledger: ActivityLedger(), processCount: groups.reduce(0) { $0 + $1.processes.count })
}

private let chrome = group("Google Chrome", bundle: "/Applications/Google Chrome.app", [proc(100, name: "Google Chrome", cpu: 40, memory: 524_288_000)])
private let chromeHelper = group("Google Chrome Helper", [proc(101, name: "Helper", cpu: 5)])
private let server = group("vite", [proc(200, arguments: ["node", "vite", "--port", "3000"], cpu: 90, ports: [3000])])

@Suite struct MCPCatalogTests {
    @MainActor @Test func everyToolHasAHandlerAndASchema() {
        #expect(MCPTools.handledTools == Set(MCPToolCatalog.tools.map(\.name)))
        for tool in MCPToolCatalog.tools {
            #expect(tool.definition["inputSchema"]?["type"] == "object")
            #expect(Set(tool.required).isSubset(of: tool.properties.keys))
        }
    }

    @Test func onlyReadToolsAreMarkedReadOnly() {
        let changing = Set(MCPToolCatalog.tools.filter { $0.effect != .read }.map(\.name))
        #expect(changing == ["quit_app", "pause_app", "resume_app", "stop_process", "stop_leftovers"])
        #expect(MCPToolCatalog.tool(named: "quit_app")?.definition["annotations"]?["destructiveHint"] == true)
        #expect(MCPToolCatalog.tool(named: "top_apps")?.definition["annotations"]?["readOnlyHint"] == true)
    }

    @Test func jsonValuesRoundTripWithWholeNumbersKeptWhole() throws {
        let value: JSONValue = ["id": 7, "ratio": 0.5, "name": "herd", "list": [true, nil]]
        let line = try #require(JSONLine.encode(value))
        #expect(String(decoding: line, as: UTF8.self) == "{\"id\":7,\"list\":[true,null],\"name\":\"herd\",\"ratio\":0.5}\n")
        #expect(try JSONDecoder().decode(JSONValue.self, from: line) == value)
    }
}

@Suite struct MCPReadToolTests {
    @Test func commandLinesLoseTheirSecrets() {
        #expect(MCPFormat.command(["node", "srv.js", "--api-key", "sk-123", "--port", "3000"]) == "node srv.js --api-key [hidden] --port 3000")
        #expect(MCPFormat.command(["env", "GITHUB_TOKEN=ghp_abc", "PORT=3000"]) == "env GITHUB_TOKEN=[hidden] PORT=3000")
        #expect(MCPFormat.command(["curl", "--password=hunter2"]) == "curl --password=[hidden]")
        #expect(MCPFormat.command(["cat", "tokens.txt"]) == "cat tokens.txt")
    }

    @Test func aVagueNameNeverPicksAnApp() throws {
        let groups = [chrome, chromeHelper, server]
        #expect(try MCPReadTools.resolve("google chrome", in: groups).id == chrome.id)
        #expect(try MCPReadTools.resolve("id:vite", in: groups).id == server.id)
        #expect(try MCPReadTools.resolve("vit", in: groups).id == server.id)
        #expect(throws: MCPToolError.self) { try MCPReadTools.resolve("chrom", in: groups) }
        #expect(throws: MCPToolError.self) { try MCPReadTools.resolve("safari", in: groups) }
    }

    @Test func topAppsRanksByTheAskedMetric() throws {
        let state = snapshot([chrome, chromeHelper, server])
        let byCPU = try MCPReadTools.topApps(state, arguments: ["limit": 1])
        #expect(byCPU["apps"] == .array([MCPReadTools.app(server)]))
        let byMemory = try MCPReadTools.topApps(state, arguments: ["sort_by": "memory", "limit": 1])
        #expect(byMemory["apps"] == .array([MCPReadTools.app(chrome)]))
        #expect(throws: MCPToolError.self) { try MCPReadTools.topApps(state, arguments: ["sort_by": "vibes"]) }
    }

    @Test func findsTheProcessListeningOnAPort() throws {
        let state = snapshot([chrome, server])
        let found = try MCPReadTools.findProcesses(state, arguments: ["port": 3000])
        #expect(found["matches"] == 1)
        guard case .array(let processes)? = found["processes"] else { Issue.record("no processes"); return }
        #expect(processes.first?["pid"] == 200)
        #expect(processes.first?["app"] == "vite")
        #expect(try MCPReadTools.findProcesses(state, arguments: ["query": "VITE"])["matches"] == 1)
        #expect(throws: MCPToolError.self) { try MCPReadTools.findProcesses(state, arguments: [:]) }
    }

    @Test func overviewReportsWholeMacNumbers() {
        let overview = MCPReadTools.systemOverview(snapshot([chrome, server]), disk: nil)
        #expect(overview["cpu_percent_of_whole_mac"] == 25)
        #expect(overview["memory"]?["used_gb"] == 8)
        #expect(overview["battery"]?["percent"] == 82)
        #expect(overview["top_cpu"] == [["name": "vite", "cpu_percent": 90], ["name": "Google Chrome", "cpu_percent": 40]])
    }

    @Test func historySeriesIsAveragedDownToAFewPoints() {
        #expect(MCPReportTools.series([1, 2, 3]) == [1, 2, 3])
        let long = MCPReportTools.series((0..<24).map(Double.init))
        #expect(long.count == 12)
        #expect(long.first == 0.5)
        #expect(long.last == 22.5)
    }
}

@Suite struct MCPActionToolTests {
    @Test func refusesProcessesThatKeepMacOSRunning() {
        let state = snapshot([group("launchd", [proc(1, name: "launchd")]), group("WindowServer", [proc(300, name: "WindowServer")])])
        #expect(throws: MCPToolError.self) { try MCPActionTools.stopProcess(arguments: ["pid": 1], snapshot: state) }
        #expect(throws: MCPToolError.self) { try MCPActionTools.stopProcess(arguments: ["pid": 300, "force": true], snapshot: state) }
        #expect(throws: MCPToolError.self) { try MCPActionTools.stopProcess(arguments: ["pid": 999], snapshot: state) }
    }

    @Test func stopsAProcessTheUserOwns() throws {
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["60"]
        try sleeper.run()
        let state = snapshot([group("sleep", [proc(sleeper.processIdentifier, name: "sleep", start: nil)])])
        let result = try MCPActionTools.stopProcess(arguments: ["pid": .number(Double(sleeper.processIdentifier))], snapshot: state)
        sleeper.waitUntilExit()
        #expect(result["done"] == true)
        #expect(sleeper.terminationReason == .uncaughtSignal)
    }

    @Test func aReusedPidIsNotStopped() throws {
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["60"]
        try sleeper.run()
        defer { sleeper.terminate() }
        // The sample claims a start time long before the real process began, as if the pid had been handed to a newcomer.
        let state = snapshot([group("sleep", [proc(sleeper.processIdentifier, name: "sleep")])])
        #expect(throws: MCPToolError.self) {
            try MCPActionTools.stopProcess(arguments: ["pid": .number(Double(sleeper.processIdentifier))], snapshot: state)
        }
        #expect(sleeper.isRunning)
    }
}

@Suite struct AssistantConnectorTests {
    private let command = "/Applications/Herd.app/Contents/MacOS/herd-mcp"

    @Test func addsHerdWithoutTouchingOtherServers() throws {
        let existing = Data(#"{"mcpServers":{"other":{"command":"x"}},"theme":"dark"}"#.utf8)
        let updated = try AssistantConnector.jsonConfig(existing, command: command, name: "config.json")
        let root = try #require(try JSONSerialization.jsonObject(with: updated) as? [String: Any])
        let servers = try #require(root["mcpServers"] as? [String: Any])
        #expect(root["theme"] as? String == "dark")
        #expect((servers["other"] as? [String: Any])?["command"] as? String == "x")
        #expect(AssistantConnector.jsonCommand(in: updated) == command)

        let removed = try AssistantConnector.jsonConfig(updated, command: nil, name: "config.json")
        #expect(AssistantConnector.jsonCommand(in: removed) == nil)
        #expect(String(decoding: removed, as: UTF8.self).contains("\"other\""))
    }

    @Test func startsANewConfigButNeverOverwritesABrokenOne() throws {
        #expect(AssistantConnector.jsonCommand(in: try AssistantConnector.jsonConfig(nil, command: command, name: "c")) == command)
        #expect(AssistantConnector.jsonCommand(in: try AssistantConnector.jsonConfig(Data("\n".utf8), command: command, name: "c")) == command)
        #expect(throws: AssistantError.unreadableConfig("c")) {
            try AssistantConnector.jsonConfig(Data("{ not json".utf8), command: command, name: "c")
        }
    }

    @Test func editsOnlyHerdsTableInCodexConfig() {
        let existing = "model = \"gpt\"\n\n[mcp_servers.other]\ncommand = \"x\"\n"
        let added = AssistantConnector.codexConfig(existing, command: command)
        #expect(added == existing + "\n[mcp_servers.herd]\ncommand = \"\(command)\"\n")
        #expect(AssistantConnector.codexCommand(in: added) == command)
        #expect(AssistantConnector.codexCommand(in: existing) == nil)

        let moved = AssistantConnector.codexConfig(added + "\n[mcp_servers.herd.env]\nA = \"1\"\n\n[profiles.x]\nb = 2\n", command: "/new/herd-mcp")
        #expect(AssistantConnector.codexCommand(in: moved) == "/new/herd-mcp")
        #expect(moved.contains("[profiles.x]\nb = 2"))
        #expect(!moved.contains("A = \"1\""))
        #expect(AssistantConnector.codexConfig(added, command: nil) == existing)
    }

    @Test func reportsWhereEachAssistantStands() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "herd-connector-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let connector = AssistantConnector(home: home, command: command)
        #expect(connector.state(for: .cursor) == .notInstalled)
        try FileManager.default.createDirectory(at: home.appending(path: ".cursor"), withIntermediateDirectories: true)
        #expect(connector.state(for: .cursor) == .disconnected)
        try connector.connect(.cursor)
        #expect(connector.state(for: .cursor) == .connected)
        #expect(AssistantConnector(home: home, command: "/elsewhere/herd-mcp").state(for: .cursor) == .outdated)
        try connector.disconnect(.cursor)
        #expect(connector.state(for: .cursor) == .disconnected)
    }
}

private final class BundleMarker {}

@Suite struct MCPSocketTests {
    private static func toolPath() -> String? {
        let path = Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent().appending(path: "herd-mcp").path
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    // Runs the real herd-mcp against a real socket, so the whole path an assistant uses is covered apart from the samplers.
    @Test func anAssistantCanListAndCallToolsOverStdio() throws {
        let tool = try #require(Self.toolPath())
        let folder = "/tmp/herd-mcp-\(getpid())"
        let path = "\(folder)/s.sock"
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let state = snapshot([chrome, server])
        let socketServer = MCPSocketServer(path: path) { request in
            guard request.tool == "find_processes", let result = try? MCPReadTools.findProcesses(state, arguments: request.arguments),
                  let line = JSONLine.encode(result) else { return ToolResponse(text: "nope", isError: true) }
            return ToolResponse(text: String(decoding: line, as: UTF8.self))
        }
        socketServer.configure(isEnabled: true)
        defer { socketServer.configure(isEnabled: false) }
        #expect(socketServer.isListening)
        var info = stat()
        #expect(stat(path, &info) == 0 && info.st_mode & 0o777 == 0o600)
        #expect(stat(folder, &info) == 0 && info.st_mode & 0o777 == 0o700)

        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.environment = ["HERD_MCP_SOCKET": path]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        let requests = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"find_processes","arguments":{"port":3000}}}"#,
            #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"rm_rf","arguments":{}}}"#,
            #"{"jsonrpc":"2.0","id":5,"method":"resources/list"}"#,
        ]
        input.fileHandleForWriting.write(Data((requests.joined(separator: "\n") + "\n").utf8))
        try input.fileHandleForWriting.close()
        let lines = output.fileHandleForReading.readDataToEndOfFile().split(separator: UInt8(ascii: "\n"))
        process.waitUntilExit()
        let replies = try lines.map { try JSONDecoder().decode(JSONValue.self, from: Data($0)) }

        #expect(replies.count == 5)
        #expect(replies[0]["result"]?["protocolVersion"] == "2025-06-18")
        #expect(replies[0]["result"]?["serverInfo"]?["name"] == "herd")
        guard case .array(let tools)? = replies[1]["result"]?["tools"] else { Issue.record("no tools"); return }
        #expect(tools.count == MCPToolCatalog.tools.count)
        #expect(replies[2]["result"]?["isError"] == false)
        guard case .array(let content)? = replies[2]["result"]?["content"], let text = content.first?["text"]?.string else {
            Issue.record("no content"); return
        }
        #expect(text.contains("\"pid\":200"))
        #expect(replies[3]["error"]?["code"] == -32602)
        #expect(replies[4]["error"]?["code"] == -32601)
    }
}
