import Darwin
import Foundation
import HerdMCPKit
import Testing
@testable import Herd

private let claudePid: pid_t = 50
private let herdPid: pid_t = 7

private func proc(
    _ pid: pid_t, ppid: pid_t = claudePid, responsible: pid_t = claudePid, name: String = "node", arguments: [String] = ["node", "server.js"],
    cwd: String? = "/Users/x/app", cpu: Double = 0, memory: UInt64 = 10_000_000, net: Double = 0, ports: [UInt16] = [],
    start: Date = Date(timeIntervalSince1970: 1)
) -> ProcessSample {
    var sample = ProcessSample(
        id: "\(pid)@1", pid: pid, ppid: ppid, responsiblePid: responsible, uid: getuid(), name: name, path: "/usr/local/bin/\(name)",
        arguments: arguments, startTime: start, cpuPercent: cpu, memoryBytes: memory, energyWatts: 0, diskReadBps: 0, diskWriteBps: 0,
        netInBps: net, netOutBps: 0, gpuPercent: 0, threads: 1, isApproximate: false, isSuspended: false
    )
    sample.listeningPorts = ports
    sample.workingDirectory = cwd
    return sample
}

private func group(_ id: String, project: String? = nil, bundle: String? = nil, name: String? = nil, _ members: [(ProcessSample, String)]) -> AppGroup {
    let processes = members.map { GroupedProcess(sample: $0.0, title: $0.1, subtitle: nil) }
    return AppGroup(
        id: id, name: name ?? id, kind: bundle == nil ? .background : .apps, bundlePath: bundle, runtime: bundle == nil ? .node : nil,
        mainPid: nil, processes: processes, metrics: processes.reduce(Metrics()) { $0 + Metrics($1.sample) }, project: project
    )
}

// Titles come from the real labels, because the leftovers list matches copies by title.
private func titled(_ samples: [ProcessSample]) -> [(ProcessSample, String)] {
    samples.map { ($0, ScriptLabel.make(runtime: .node, arguments: $0.arguments, workingDirectory: $0.workingDirectory).title) }
}

private let claude = group("bundle:claude", bundle: "/Applications/Claude.app", name: "Claude", [(proc(claudePid, ppid: 1, responsible: claudePid, name: "Claude"), "Claude")])

// The pids here are made up, so nothing may ask macOS about them.
private func report(
    _ groups: [AppGroup], ledger: ActivityLedger = ActivityLedger(), listening: Set<pid_t> = [], online: @escaping (pid_t) -> Bool = { _ in false }
) -> ProjectReport {
    ProjectInsights.report(groups: [claude] + groups, ledger: ledger, selfPid: herdPid, isListening: listening.contains, hasNetworkSocket: online)
}

private func ledger(idle: [pid_t: TimeInterval], networkMeasured: TimeInterval = .infinity) -> ActivityLedger {
    let now = Date(timeIntervalSince1970: 100_000)
    let entries = Dictionary(uniqueKeysWithValues: idle.map { pid, seconds in
        let lastActive = now.addingTimeInterval(-seconds)
        let quietSince = now.addingTimeInterval(-min(seconds, networkMeasured))
        return ("\(pid)@1", ActivityLedger.Entry(firstSeen: lastActive.addingTimeInterval(-1), lastActive: lastActive, quietSince: quietSince))
    })
    return ActivityLedger(date: now, entries: entries)
}

@Suite struct DuplicateDetectionTests {
    @Test func normalizesScopeVersionAndCase() {
        #expect(ProjectInsights.normalizedName("@Playwright/MCP@1.2.3") == "mcp")
        #expect(ProjectInsights.normalizedName("playwright-mcp@latest") == "playwright-mcp")
        #expect(ProjectInsights.normalizedName("Context7-MCP") == "context7-mcp")
    }

    @Test func groupsCopiesAcrossRuntimeGroupsAndNeedsTwo() throws {
        let result = report([
            group("runtime:Node.js|claude", [(proc(100), "context7-mcp"), (proc(102), "desktop-commander")]),
            group("project:/Users/x/app", project: "/Users/x/app", [(proc(101, memory: 20_000_000), "Context7-MCP@1.0")]),
        ])
        let set = try #require(result.duplicates.first)
        #expect(result.duplicates.count == 1)
        #expect(set.key == "context7-mcp")
        #expect(set.copies.map(\.root.pid).sorted() == [100, 101])
        #expect(set.totalMemory == 30_000_000)
        #expect(set.copies.allSatisfy { $0.launcher?.name == "Claude" })
        #expect(set.copies.first { $0.root.pid == 101 }?.projectName == "app")
    }

    @Test func foldsAnNpxWrapperAndItsServerIntoOneCopy() throws {
        let result = report([
            group("runtime:Node.js|claude", [
                (proc(200, arguments: ["npm exec @playwright/mcp@latest", "", ""]), "@playwright/mcp"),
                (proc(201, ppid: 200), "playwright-mcp"),
                (proc(300), "playwright-mcp"),
            ]),
        ])
        let set = try #require(result.duplicates.first)
        #expect(set.copies.count == 2)
        let wrapped = try #require(set.copies.first { $0.root.pid == 200 })
        #expect(wrapped.title == "playwright-mcp")
        #expect(wrapped.members.map(\.sample.pid) == [200, 201])
        #expect(wrapped.memory == 20_000_000)
    }
}

@Suite struct OrphanDetectionTests {
    @Test func requiresADeadResponsibleProcess() {
        let result = report([
            group("runtime:Python", [
                (proc(400, ppid: 1, responsible: 999, name: "python3"), "notebooklm-mcp"),
                (proc(401, ppid: 1, responsible: 401, name: "python3"), "agent"),
                (proc(402, ppid: 1, responsible: claudePid, name: "python3"), "helper"),
            ]),
        ])
        #expect(result.orphans.map(\.root.pid) == [400])
        #expect(result.orphans.first?.launcher == nil)
    }

    @Test func launchdAgentsWithLiveOrSelfResponsibleAreNotOrphans() {
        let live: Set<pid_t> = [claudePid, 500]
        #expect(!ProjectInsights.isOrphan(proc(500, ppid: 1, responsible: 500), livePids: live))
        #expect(!ProjectInsights.isOrphan(proc(501, ppid: 1, responsible: claudePid), livePids: live))
        #expect(ProjectInsights.isOrphan(proc(502, ppid: 1, responsible: 998), livePids: live))
        #expect(ProjectInsights.isOrphan(proc(503, ppid: 40, responsible: 998), livePids: live))
    }
}

@Suite struct IdleTrackingTests {
    @Test func measuresQuietTimeSinceLastActivityAndDropsExitedProcesses() {
        let start = Date(timeIntervalSince1970: 1_000)
        let first = ActivityLedger().recording([proc(1, cpu: 5), proc(2), proc(3, net: 4_096)], measuresNetwork: true, at: start)
        let later = stride(from: 5.0, through: 600, by: 5).reduce(first) { ledger, seconds in
            ledger.recording([proc(1), proc(2), proc(3)], measuresNetwork: true, at: start.addingTimeInterval(seconds))
        }
        #expect(later.idle("1@1") == 600)
        #expect(later.idle("2@1") == 600)
        #expect(later.idle("3@1") == 600)
        let latest = later.recording([proc(1, cpu: 0.6), proc(4)], measuresNetwork: true, at: start.addingTimeInterval(605))
        #expect(latest.idle("1@1") == 0)
        #expect(latest.idle("4@1") == 0)
        #expect(latest.idle("2@1") == nil)
        #expect(latest.entries["4@1"]?.firstSeen == start.addingTimeInterval(605))
    }

    @Test func sleepAndPausesAreNotIdleTime() {
        let start = Date(timeIntervalSince1970: 1_000)
        var ledger = ActivityLedger().recording([proc(1, cpu: 5), proc(2)], measuresNetwork: true, at: start)
        ledger = ledger.recording([proc(1), proc(2)], measuresNetwork: true, at: start.addingTimeInterval(5))
        ledger = ledger.recording([proc(1), proc(2)], measuresNetwork: true, at: start.addingTimeInterval(8 * 3_600))
        #expect(ledger.idle("1@1") == 5)
        #expect(ledger.idle("2@1") == 5)
        ledger = ledger.recording([proc(1), proc(2)], measuresNetwork: true, at: start.addingTimeInterval(8 * 3_600 + 5))
        #expect(ledger.idle("1@1") == 10)
        #expect(ledger.idle("2@1") == 10)
    }

    @Test func aPausedProcessDoesNotGetMoreIdle() {
        let start = Date(timeIntervalSince1970: 1_000)
        var paused = proc(1)
        paused.isSuspended = true
        let ledger = ActivityLedger().recording([proc(1)], measuresNetwork: true, at: start).recording([paused], measuresNetwork: true, at: start.addingTimeInterval(5))
        #expect(ledger.idle("1@1") == 0)
    }

    @Test func timeWithoutNetworkReadingsDoesNotProveIdleness() {
        var ledger = ActivityLedger()
        func record(from start: Double, through end: Double, measuresNetwork: Bool) {
            for second in stride(from: start, through: end, by: 5) {
                ledger = ledger.recording([proc(1)], measuresNetwork: measuresNetwork, at: Date(timeIntervalSince1970: second))
            }
        }
        record(from: 0, through: 100, measuresNetwork: true)
        #expect(ledger.idle("1@1") == 100)
        #expect(ledger.provenIdle("1@1") == 100)
        record(from: 105, through: 200, measuresNetwork: false)
        #expect(ledger.idle("1@1") == 200)
        #expect(ledger.provenIdle("1@1") == 0)
        record(from: 205, through: 250, measuresNetwork: true)
        #expect(ledger.idle("1@1") == 250)
        #expect(ledger.provenIdle("1@1") == 50)
    }

    @Test func belowThresholdActivityStaysIdle() {
        #expect(!ActivityLedger.isActive(proc(1, cpu: 0.4, net: 1_000)))
        #expect(ActivityLedger.isActive(proc(1, cpu: 0.5)))
        #expect(ActivityLedger.isActive(proc(1, net: 1_024)))
    }

    @Test func projectIdleIsTheQuietestTimeAcrossItsProcesses() throws {
        let project = group("project:/Users/x/web", project: "/Users/x/web", [
            (proc(10, ports: [3000], start: Date(timeIntervalSince1970: 50)), "vite"),
            (proc(11, name: "python3", ports: [8000, 3000], start: Date(timeIntervalSince1970: 20)), "api.py"),
        ])
        let summary = try #require(report([project], ledger: ledger(idle: [10: 4_000, 11: 120])).projects.first)
        #expect(summary.idle == 120)
        #expect(summary.ports == [3000, 8000])
        #expect(summary.runtimes == [.node, .python])
        #expect(summary.oldestStart == Date(timeIntervalSince1970: 20))
        #expect(summary.name == "web")
        #expect(summary.launchers.map(\.name) == ["Claude"])
        #expect(!summary.isUnowned)
    }

    @Test func formatsCompactDurations() {
        #expect(ProjectInsights.compactDuration(30) == "<1m")
        #expect(ProjectInsights.compactDuration(12 * 60) == "12m")
        #expect(ProjectInsights.compactDuration(3 * 3_600 + 1_200) == "3h")
        #expect(ProjectInsights.compactDuration(50 * 3_600) == "2d")
    }
}

@Suite struct SafeToStopTests {
    private let copies = group("runtime:Node.js|claude", [
        (proc(600), "context7-mcp"),
        (proc(601, start: Date(timeIntervalSince1970: 500)), "context7-mcp"),
        (proc(602, ppid: 1, responsible: 999), "context7-mcp"),
        (proc(603, ppid: herdPid, responsible: 999), "context7-mcp"),
        (proc(604, ppid: 1, responsible: 999, name: "launchd"), "context7-mcp"),
    ])

    @Test func stopsLongIdleOrphansOnly() throws {
        let result = report([copies], ledger: ledger(idle: [600: 31.0 * 60, 601: 10.0 * 60, 602: 31.0 * 60, 603: 7_200, 604: 7_200]))
        let set = try #require(result.duplicates.first)
        let safe = Set(set.copies.filter(\.isSafeToStop).map(\.root.pid))
        #expect(safe == [602])
        #expect(result.leftovers.map(\.root.pid) == [602])
        #expect(result.reclaimableMemory == 10_000_000)
    }

    @Test func neverOffersHerdsOwnOrProtectedProcesses() throws {
        let result = report([copies], ledger: ledger(idle: [603: 7_200, 604: 7_200]))
        let byPid = Dictionary(uniqueKeysWithValues: try #require(result.duplicates.first).copies.map { ($0.root.pid, $0) })
        #expect(byPid[603]?.isProtected == true)
        #expect(byPid[604]?.isProtected == true)
        #expect(byPid[603]?.isSafeToStop == false)
        #expect(byPid[604]?.isSafeToStop == false)
    }

    @Test func catchAllsAreUnownedAndCantBeStoppedAsAGroup() throws {
        let unowned = try #require(report([copies]).unowned.first)
        #expect(unowned.isUnowned)
        #expect(!unowned.isSafeQuitTarget)
    }
}

@Suite struct LiveSessionTests {
    private static let hours: TimeInterval = 2 * 3_600
    private static let packages = [("@playwright/mcp@latest", "playwright-mcp"), ("@modelcontextprotocol/server-pdf", "mcp-pdf-server"), ("desktop-commander", "desktop-commander")]
    // npx starts as a plain node script, then npm renames it twice while it loads.
    private static let npxStages: [@Sendable (String) -> [String]] = [
        { ["node", "/opt/homebrew/bin/npx", "-y", $0] }, { _ in ["npm", "", "", ""] }, { ["npm exec \($0)", "", "", ""] },
    ]

    private static let sessions = group("bundle:claude-code", bundle: "/Users/x/claude.app", name: "claude", [60, 70].map {
        (proc($0, ppid: 1, responsible: $0, name: "claude"), "claude")
    })

    private func npxServer(_ pid: pid_t, session: pid_t, responsible: pid_t, wrapper: [String], bin: String) -> [ProcessSample] {
        let start = Date(timeIntervalSince1970: Double(pid) * 100)
        let script = "/Users/x/.npm/_npx/\(bin)/node_modules/.bin/\(bin)"
        return [
            proc(pid, ppid: session, responsible: responsible, arguments: wrapper, start: start),
            proc(pid + 1, ppid: pid, responsible: responsible, arguments: ["node", script], start: start),
        ]
    }

    private func nodeReport(
        _ samples: [ProcessSample], idle: TimeInterval = hours, others: [AppGroup] = [], listening: Set<pid_t> = []
    ) -> ProjectReport {
        let quiet = Dictionary(uniqueKeysWithValues: samples.map { ($0.pid, idle) })
        return report([Self.sessions, group("runtime:Node.js", titled(samples))] + others, ledger: ledger(idle: quiet), listening: listening)
    }

    private func leftovers(
        _ samples: [ProcessSample], idle: TimeInterval = hours, others: [AppGroup] = [], listening: Set<pid_t> = []
    ) -> [pid_t] {
        nodeReport(samples, idle: idle, others: others, listening: listening).leftovers.map(\.root.pid)
    }

    @Test(arguments: 0..<3) func keepsDifferentNpxServersOfOneSession(stage: Int) {
        let samples = Self.packages.enumerated().flatMap { index, tool in
            npxServer(pid_t(100 + index * 10), session: 60, responsible: 60, wrapper: Self.npxStages[stage](tool.0), bin: tool.1)
        }
        #expect(leftovers(samples).isEmpty)
        #expect(nodeReport(samples).duplicates.isEmpty)
    }

    // Two Claude sessions can share one responsible process, the Claude app or the terminal both run in.
    @Test(arguments: 0..<3) func keepsTheOnlyPlaywrightServerOfEachLiveSession(stage: Int) throws {
        let (package, bin) = Self.packages[0]
        let samples = [(100, 60), (200, 70)].flatMap { pid, session in
            npxServer(pid_t(pid), session: pid_t(session), responsible: claudePid, wrapper: Self.npxStages[stage](package), bin: bin)
        }
        #expect(leftovers(samples).isEmpty)
        let set = try #require(nodeReport(samples).duplicates.first)
        #expect(set.title == "playwright-mcp")
        #expect(set.copies.count == 2)
    }

    @Test func keepsNpxCopiesWhoseServerIsNotVisible() {
        #expect(leftovers([proc(100, arguments: ["npm", "", ""]), proc(200, arguments: ["npm", "", ""], start: Date(timeIntervalSince1970: 500))]).isEmpty)
    }

    // One server set up for two accounts differs only in its environment, and either one can restart long after the other.
    @Test func keepsIdenticalCopiesWhileTheirSessionRuns() {
        #expect(leftovers([proc(100), proc(200, start: Date(timeIntervalSince1970: 900))]).isEmpty)
        let (package, bin) = Self.packages[0]
        let twice = [100, 200].flatMap { npxServer($0, session: 60, responsible: 60, wrapper: Self.npxStages[2](package), bin: bin) }
        #expect(leftovers(twice).isEmpty)
    }

    @Test func keepsProgramsThatOnlyShareAFileName() {
        let later = Date(timeIntervalSince1970: 500)
        #expect(leftovers([
            proc(100, arguments: ["node", "sidecars/citations_viewer/dist/mcp_entry.cjs"]),
            proc(200, arguments: ["node", "sidecars/curated_dataset_viewer/dist/mcp_entry.cjs"], start: later),
        ]).isEmpty)
        #expect(leftovers([proc(100, cwd: "/Users/x/shop"), proc(200, cwd: "/Users/x/blog", start: later)]).isEmpty)
        #expect(leftovers([
            proc(100, arguments: ["node", "server.js", "--db", "a"]), proc(200, arguments: ["node", "server.js", "--db", "b"], start: later),
        ]).isEmpty)
        #expect(leftovers([proc(100, cwd: nil), proc(200, cwd: nil, start: later)]).isEmpty)
        #expect(leftovers([proc(100, arguments: ["npm run dev", "", ""]), proc(200, arguments: ["npm run dev", "", ""], start: later)]).isEmpty)
    }

    @Test func keepsCopiesThatListenOnAPort() {
        #expect(leftovers([proc(100, ports: [8764]), proc(200, ports: [8764], start: Date(timeIntervalSince1970: 500))]).isEmpty)
        #expect(leftovers([proc(100, ppid: 1, responsible: 999, ports: [3000])]).isEmpty)
        #expect(leftovers([proc(100, ppid: 1, responsible: 999), proc(101, ppid: 100, responsible: 999, ports: [3000])]).isEmpty)
    }

    // A tick reads only the TCP ports of dev tools, so a Unix socket or a helper such as ssh shows no ports.
    @Test func keepsAnOrphanWithASocketTheSamplerDoesNotRead() {
        let orphan = proc(100, ppid: 1, responsible: 999)
        let tunnel = group("proc:ssh", [(proc(101, ppid: 100, responsible: 999, name: "ssh"), "ssh")])
        #expect(leftovers([orphan], others: [tunnel]) == [100])
        #expect(leftovers([orphan], others: [tunnel], listening: [100]).isEmpty)
        #expect(leftovers([orphan], others: [tunnel], listening: [101]).isEmpty)
    }

    // Light mode measures network use only while a window is open, so a job that only uploads looks idle.
    @Test func keepsAnOrphanWhoseNetworkUseWasNotMeasured() {
        let orphans = group("runtime:Node.js", titled([100, 200, 300].map { proc($0, ppid: 1, responsible: 999) }))
        let curl = group("proc:curl", [(proc(201, ppid: 200, responsible: 999, name: "curl"), "curl")])
        let idle = [100, 200, 201, 300].reduce(into: [pid_t: TimeInterval]()) { $0[$1] = Self.hours }
        let offered = { (measured: TimeInterval) in
            report([orphans, curl], ledger: ledger(idle: idle, networkMeasured: measured), online: { [100, 201].contains($0) }).leftovers.map(\.root.pid)
        }
        #expect(offered(0) == [300])
        #expect(offered(29 * 60) == [300])
        #expect(offered(30 * 60) == [100, 200, 300])
    }

    @Test func looksForNetworkSocketsOnlyInWhatWouldBeOffered() {
        let samples = [
            proc(100), proc(200, ppid: 1, responsible: 999, ports: [3000]), proc(300, ppid: 1, responsible: 999), proc(400, ppid: 1, responsible: 999),
        ]
        var asked: [pid_t] = []
        let quiet = ledger(idle: [100: Self.hours, 200: Self.hours, 300: 60, 400: Self.hours], networkMeasured: 0)
        _ = report([group("runtime:Node.js", titled(samples))], ledger: quiet, online: { asked.append($0); return true })
        #expect(asked == [400])
    }

    private static let socketPath = FileManager.default.temporaryDirectory.appending(path: "herd-\(UUID().uuidString.prefix(8)).sock").path
    private static let udpPort = Int.random(in: 20_000..<49_000)

    @Test(arguments: [
        ("nc", ["-lU", socketPath], true), ("nc", ["-l", "127.0.0.1", "0"], true), ("nc", ["-u", "-l", "127.0.0.1", "\(udpPort)"], true),
        ("nc", ["-u", "-l", "127.0.0.1", "0"], false), ("nc", ["-u", "-p", "\(udpPort + 1)", "127.0.0.1", "9"], false),
        ("perl", ["-MSocket", "-e", "socket(S, PF_INET, SOCK_DGRAM, 0); send(S, 'x', 0, sockaddr_in(9, INADDR_LOOPBACK)); sleep 30"], false),
    ])
    func tellsListenersFromClients(tool: String, arguments: [String], expected: Bool) async throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/\(tool)")
        child.arguments = arguments
        child.standardInput = Pipe()
        try child.run()
        defer {
            child.terminate()
            try? FileManager.default.removeItem(atPath: Self.socketPath)
        }
        var isListening = false
        for _ in 0..<50 where !isListening {
            try await Task.sleep(for: .milliseconds(20))
            isListening = ProcessIntrospection.isListening(child.processIdentifier)
        }
        #expect(child.isRunning)
        #expect(isListening == expected)
        #expect(ProcessIntrospection.hasNetworkSocket(child.processIdentifier) == !arguments.contains("-lU"))
    }

    // macOS makes a debugged process the child of its debugger, so a script debugged by its own child is also its own ancestor.
    @Test func survivesAScriptDebuggedByItsOwnChild() {
        let script = proc(100, ppid: 102, responsible: 999)
        let debugger = group("proc:lldb", [
            (proc(101, ppid: 100, responsible: 999, name: "lldb", ports: [4000]), "lldb"), (proc(102, ppid: 101, responsible: 999, name: "debugserver"), "debugserver"),
        ])
        let result = nodeReport([script], others: [debugger])
        #expect(result.orphans.map(\.root.pid) == [100])
        #expect(result.orphans.first?.isListening == true)
        #expect(result.leftovers.isEmpty)
    }

    @Test func offersAnOrphanOnlyOnceItHasBeenIdle() {
        let orphan = proc(100, ppid: 1, responsible: 999)
        #expect(leftovers([orphan], idle: 0).isEmpty)
        #expect(leftovers([orphan], idle: 29 * 60).isEmpty)
        #expect(leftovers([orphan], idle: 30 * 60) == [100])
    }

    @Test func tellsAssistantsWhyACopyIsKept() throws {
        // Above the highest pid macOS hands out, because an assistant's report asks macOS about each orphan.
        let base: pid_t = 3_000_000
        let client = Process()
        client.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        client.arguments = ["-u", "127.0.0.1", "9"]
        client.standardInput = Pipe()
        try client.run()
        defer { client.terminate() }
        let connected = client.processIdentifier
        while client.isRunning, !ProcessIntrospection.hasNetworkSocket(connected) { usleep(10_000) }
        let samples = [
            proc(base), proc(base + 1, start: Date(timeIntervalSince1970: 500)),
            proc(base + 2, ppid: 1, responsible: 999), proc(base + 3, ppid: 1, responsible: 999, ports: [3000]),
            proc(connected, ppid: 1, responsible: 999),
        ]
        let quiet: [pid_t: TimeInterval] = [base: Self.hours, base + 1: Self.hours, base + 2: 0, base + 3: Self.hours, connected: Self.hours]
        let snapshot = MCPSnapshot(
            system: SystemSnapshot(), groups: [claude, group("runtime:Node.js", titled(samples))],
            ledger: ledger(idle: quiet, networkMeasured: 0), processCount: 6
        )
        guard case .array(let sets)? = MCPReportTools.devProjects(snapshot)["duplicates"], case .array(let copies)? = sets.first?["copies"] else {
            Issue.record("no copies")
            return
        }
        let reasons = Dictionary(uniqueKeysWithValues: copies.map { ($0["pid"]?.int ?? 0, $0["why"]?.string) })
        #expect(reasons[Int(base)] == "A session may still use it.")
        #expect(reasons[Int(base + 1)] == "A session may still use it.")
        #expect(reasons[Int(base + 2)] == "The app that started it has quit, but it has not been idle for 30 minutes.")
        #expect(reasons[Int(base + 3)] == "It is waiting for connections, so something may still use it.")
        #expect(reasons[Int(connected)] == "It has a network connection Herd wasn't measuring, so it may still be busy.")
        #expect(copies.allSatisfy { $0["safe_to_stop"] == false })
        #expect(try MCPActionTools.stopLeftovers(snapshot: snapshot)["message"]?.string == "Nothing is safe to stop right now.")
    }

    // tmux and the shells in it keep running after the terminal that opened them quits.
    @Test func keepsWorkWhoseParentIsStillRunning() {
        let tmux = group("proc:tmux", [(proc(80, ppid: 1, responsible: 999, name: "tmux"), "tmux"), (proc(81, ppid: 80, responsible: 999, name: "zsh"), "zsh")])
        #expect(leftovers([proc(100, ppid: 81, responsible: 999)], others: [tmux]).isEmpty)
    }

    @MainActor @Test func keepsAnOrphanWhoseHelperIsBusy() {
        let quiet = group("runtime:Python", [(proc(100, ppid: 1, responsible: 999, name: "python3"), "encode.py")])
        let busy = group("proc:ffmpeg", [(proc(101, ppid: 100, responsible: 999, name: "ffmpeg", cpu: 300), "ffmpeg")])
        let tracker = ProjectTracker()
        for second in stride(from: 0.0, through: Self.hours, by: 5) {
            tracker.record([quiet, busy], measuresNetwork: true, at: Date(timeIntervalSince1970: second))
        }
        #expect(report([quiet, busy], ledger: tracker.ledger).leftovers.isEmpty)
        #expect(report([quiet], ledger: tracker.ledger).leftovers.map(\.root.pid) == [100])
    }

    // Herd reads 0% for a program root runs, such as top, unless its helper is on.
    @MainActor @Test(arguments: [true, false]) func keepsAnOrphanWhoseHelperHerdCannotRead(measuresNetwork: Bool) {
        var top = proc(101, ppid: 100, responsible: 999, name: "top")
        top.isUnavailable = true
        let groups = [group("runtime:Python", [(proc(100, ppid: 1, responsible: 999, name: "python3"), "watch.py")]), group("proc:top", [(top, "top")])]
        let tracker = ProjectTracker()
        for second in stride(from: 0.0, through: Self.hours, by: 5) {
            tracker.record(groups, measuresNetwork: measuresNetwork, at: Date(timeIntervalSince1970: second))
        }
        #expect(report(groups, ledger: tracker.ledger).leftovers.isEmpty)
    }
}
