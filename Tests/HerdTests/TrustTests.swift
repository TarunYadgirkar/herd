import Darwin
import Foundation
import Testing
@testable import Herd

private func sample(pid: pid_t, name: String, path: String, arguments: [String], cwd: String?, startTime: Date? = Date(timeIntervalSince1970: 1)) -> ProcessSample {
    ProcessSample(
        id: "\(pid)", pid: pid, ppid: 1, responsiblePid: pid, uid: getuid(), name: name, path: path, arguments: arguments,
        startTime: startTime, cpuPercent: 50, memoryBytes: 1_000_000, energyWatts: 2, diskReadBps: 0, diskWriteBps: 0,
        netInBps: 1_000, netOutBps: 0, gpuPercent: 0, threads: 1, isApproximate: false, isSuspended: false, workingDirectory: cwd
    )
}

private func makeProject(_ root: URL, marker: String) throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: root.appending(path: marker).path, contents: Data())
}

@Suite struct ProjectOwnershipTests {
    private let home = FileManager.default.temporaryDirectory.appending(path: "herd-home-\(UUID().uuidString)")

    @Test func splitsUnrelatedNodeJobsByProject() throws {
        let web = home.appending(path: "code/web")
        let api = home.appending(path: "code/api")
        try makeProject(web, marker: "package.json")
        try makeProject(api, marker: "package.json")
        let grouper = AppGrouper(projects: ProjectResolver(home: home.path))
        let groups = grouper.group([
            sample(pid: 10, name: "node", path: "/usr/local/bin/node", arguments: ["node", "server.js"], cwd: web.path),
            sample(pid: 11, name: "node", path: "/usr/local/bin/node", arguments: ["node", "\(api.path)/src/index.js"], cwd: "/"),
            sample(pid: 12, name: "node", path: "/usr/local/bin/node", arguments: ["node", "worker.js"], cwd: web.appending(path: "jobs").path),
        ], regularAppPids: [])
        let byProject = Dictionary(uniqueKeysWithValues: groups.compactMap { group in group.project.map { ($0, group) } })
        #expect(byProject[web.path]?.pids.sorted() == [10, 12])
        #expect(byProject[api.path]?.pids == [11])
        #expect(groups.allSatisfy { $0.isSafeQuitTarget })
    }

    @Test func leavesProcessesWithoutAProjectInACatchAllThatCantBeQuitAsAGroup() throws {
        let grouper = AppGrouper(projects: ProjectResolver(home: home.path))
        let groups = grouper.group([
            sample(pid: 20, name: "python3", path: "/usr/bin/python3", arguments: ["python3", "-c", "pass"], cwd: "/"),
            sample(pid: 21, name: "python3", path: "/usr/bin/python3", arguments: ["python3"], cwd: "/tmp"),
        ], regularAppPids: [])
        let catchAll = try #require(groups.first { $0.id == "runtime:Python" })
        #expect(catchAll.project == nil)
        #expect(!catchAll.isSafeQuitTarget)
        #expect(!ProcessActions.canAct(on: catchAll, action: .quit))
        #expect(ProcessActions.canAct(on: catchAll, action: .resume))
    }

    @Test func ignoresInstalledToolingWhenFindingTheProject() throws {
        let app = home.appending(path: "code/app")
        try makeProject(app, marker: "pyproject.toml")
        let resolver = ProjectResolver(home: home.path)
        let tool = sample(pid: 30, name: "node", path: "/usr/local/bin/node", arguments: ["node", "\(home.path)/.npm/_npx/abc/node_modules/.bin/mcp"], cwd: app.path)
        #expect(resolver.project(for: tool) == app.path)
    }
}

@Suite struct MeasuredTimeTests {
    @MainActor @Test func dailyTotalsUseElapsedTimeAndCapRatesAcrossGaps() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "herd-archive-\(UUID().uuidString)")
        let archive = HistoryArchive(directory: directory)
        let grouper = AppGrouper(projects: ProjectResolver(home: "/nonexistent"))
        let groups = grouper.group([sample(pid: 40, name: "tool", path: "/Users/x/bin/tool", arguments: ["tool"], cwd: nil)], regularAppPids: [])
        archive.record(SystemSnapshot(), groups: groups, elapsed: 30, rateWindow: 6, at: Date())
        let usage = try #require(archive.appUsageToday.first)
        #expect(abs(usage.cpuSeconds - 15) < 0.001)
        #expect(abs(usage.energyWattHours - 2.0 * 30 / 3_600) < 0.000_001)
        #expect(abs(usage.networkBytes - 6_000) < 0.001)
    }

    @MainActor @Test func wholeMacEnergyNoAppAccountsForIsReportedApart() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "herd-archive-\(UUID().uuidString)")
        let archive = HistoryArchive(directory: directory)
        let grouper = AppGrouper(projects: ProjectResolver(home: "/nonexistent"))
        let groups = grouper.group([sample(pid: 41, name: "tool", path: "/Users/x/bin/tool", arguments: ["tool"], cwd: nil)], regularAppPids: [])
        var system = SystemSnapshot()
        system.power = PowerReading(cpuWatts: 2, systemWatts: 20)
        archive.record(system, groups: groups, elapsed: 3_600, rateWindow: 6, at: Date())
        let appEnergy = archive.appUsageToday.reduce(0) { $0 + $1.energyWattHours }
        #expect(abs(archive.otherHardwareWattHoursToday - (20 - appEnergy)) < 0.000_001)
    }
}

@Suite(.serialized) struct PauseRecoveryTests {
    // The list of paused processes is shared, so this must not wait where another test that pauses something could run.
    @MainActor @Test func resumesProcessesHerdPausedWhenAskedToRecover() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { child.terminate() }
        let pid = child.processIdentifier
        let kernel = try #require(KernelProcessList.process(pid))
        let target = sample(pid: pid, name: "sleep", path: "/bin/sleep", arguments: ["sleep", "30"], cwd: nil, startTime: kernel.startTime)
        #expect(ProcessActions.perform(.suspend, on: target).succeeded == 1)
        usleep(100_000)
        #expect(KernelProcessList.process(pid)?.isStopped == true)
        #expect(PauseLedger.resumeAll() == 1)
        usleep(100_000)
        #expect(KernelProcessList.process(pid)?.isStopped == false)
    }
}

@Suite struct LeftoverSafetyTests {
    private func copy(pid: pid_t, session: pid_t, started: Double, idle: TimeInterval, orphan: Bool = false) -> ProcessCopy {
        var process = sample(pid: pid, name: "node", path: "/usr/local/bin/node", arguments: ["node", "mcp"], cwd: nil, startTime: Date(timeIntervalSince1970: started))
        process = ProcessSample(
            id: process.id, pid: pid, ppid: session, responsiblePid: session, uid: process.uid, name: process.name, path: process.path,
            arguments: process.arguments, startTime: process.startTime, cpuPercent: 0, memoryBytes: 100, energyWatts: 0, diskReadBps: 0,
            diskWriteBps: 0, netInBps: 0, netOutBps: 0, gpuPercent: 0, threads: 1, isApproximate: false, isSuspended: false
        )
        return ProcessCopy(
            title: "playwright-mcp", key: "playwright-mcp", members: [LabeledProcess(sample: process, label: "playwright-mcp")],
            groupID: "runtime:Node.js", projectName: nil, launcher: nil, idle: idle, isOrphan: orphan, isProtected: false
        )
    }

    @Test func neverOffersALiveSessionsCopies() throws {
        let hour: TimeInterval = 3_600
        let sets = ProjectInsights.duplicates(in: [
            copy(pid: 1001, session: 500, started: 10, idle: hour),
            copy(pid: 1002, session: 500, started: 20, idle: hour),
            copy(pid: 1003, session: 600, started: 30, idle: hour),
            copy(pid: 1004, session: 1, started: 40, idle: hour, orphan: true),
            copy(pid: 1005, session: 1, started: 50, idle: 0, orphan: true),
            copy(pid: 1006, session: 700, started: 60, idle: hour, orphan: true),
        ])
        let copies = try #require(sets.first).copies
        let safe = Set(copies.filter { $0.isSafeToStop }.map(\.root.pid))
        #expect(safe == [1004])
    }
}

@Suite(.serialized) struct AlertQuitTests {
    private func startSleep() throws -> (child: Process, sample: ProcessSample) {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        return (child, try running(child.processIdentifier, name: "sleep"))
    }

    private func running(_ pid: pid_t, name: String) throws -> ProcessSample {
        let started = try #require(KernelProcessList.process(pid)).startTime
        return sample(pid: pid, name: name, path: "/bin/\(name)", arguments: [name], cwd: nil, startTime: started)
    }

    private func scripts(_ samples: [ProcessSample], project: String? = nil) -> AppGroup {
        AppGroup(
            id: project.map { "project:\($0)" } ?? "runtime:Python|com.apple.Terminal", name: "Python (via Terminal)", kind: .background, bundlePath: nil,
            runtime: .python, mainPid: nil, processes: samples.map { GroupedProcess(sample: $0, title: "job.py", subtitle: nil) },
            metrics: Metrics(), project: project
        )
    }

    private func processIDs(rememberedFor group: AppGroup) -> [String] {
        AlertAction.userInfo(for: group)["processIDs"] as? [String] ?? []
    }

    @MainActor @Test func quittingFromAnOldAlertSparesANewRunInTheSameGroup() throws {
        let first = try startSleep()
        let alerted = processIDs(rememberedFor: scripts([first.sample]))
        first.child.terminate()
        first.child.waitUntilExit()
        let second = try startSleep()
        defer { second.child.terminate() }
        if let target = AlertAction.quitTarget(in: scripts([second.sample]), processIDs: alerted) {
            _ = ProcessActions.perform(.quit, on: target)
        }
        usleep(200_000)
        #expect(second.child.isRunning)
    }

    @MainActor @Test func quittingStopsOnlyTheProcessesTheAlertWasAbout() throws {
        let first = try startSleep()
        let second = try startSleep()
        defer { [first, second].forEach { $0.child.terminate() } }
        for project in [nil, "/Users/x/code/app"] as [String?] {
            let alerted = processIDs(rememberedFor: scripts([first.sample], project: project))
            let target = try #require(AlertAction.quitTarget(in: scripts([first.sample, second.sample], project: project), processIDs: alerted))
            #expect(target.pids == [first.sample.pid])
        }
        let target = try #require(AlertAction.quitTarget(in: scripts([first.sample]), processIDs: [first.sample.id]))
        #expect(ProcessActions.perform(.quit, on: target).succeeded == 1)
        first.child.waitUntilExit()
        #expect(second.child.isRunning)
    }

    // A script that runs one job after another is on a later job than the alert named by the time Quit App is clicked.
    // The shell between them stands for npm's, which is filed outside the project's group.
    @MainActor @Test func quittingAlsoStopsTheJobAnAlertedScriptHasStartedSince() throws {
        let script = Process()
        let output = Pipe()
        script.executableURL = URL(fileURLWithPath: "/bin/sh")
        script.arguments = ["-c", "for job in 1 2; do sh -c '/bin/sleep 30 & echo $!; wait'; done"]
        script.standardOutput = output
        try script.run()
        let nextJob = {
            let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            return try running(#require(pid_t(line.trimmingCharacters(in: .whitespacesAndNewlines))), name: "sleep")
        }
        let parent = try running(script.processIdentifier, name: "python3")
        let firstJob = try nextJob()
        let alerted = processIDs(rememberedFor: scripts([parent, firstJob], project: "/Users/x/code/app"))
        kill(firstJob.pid, SIGTERM)
        let secondJob = try nextJob()
        let unrelated = try startSleep()
        defer {
            [script, unrelated.child].forEach { $0.terminate() }
            kill(secondJob.pid, SIGTERM)
        }
        for project in ["/Users/x/code/app", nil] {
            let target = try #require(AlertAction.quitTarget(in: scripts([parent, secondJob, unrelated.sample], project: project), processIDs: alerted))
            #expect(target.pids == [parent.pid, secondJob.pid])
        }
    }

    // macOS makes a debugged process the child of its debugger, which can be something it started itself.
    @Test func quittingFindsItsJobsWhenAProcessIsItsOwnAncestor() {
        let samples = [78, 79].map { sample(pid: $0, name: "python3", path: "/usr/bin/python3", arguments: ["python3", "job.py"], cwd: nil) }
        let parents: [pid_t: pid_t] = [78: 80, 80: 81, 81: 78, 79: 90, 90: 1]
        #expect(AlertAction.quitTarget(in: scripts(samples), processIDs: [samples[0].id], parents: { [parents[$0]].compactMap(\.self) })?.pids == [78])
        #expect(AlertAction.quitTarget(in: scripts(samples), processIDs: [samples[1].id], parents: { [parents[$0]].compactMap(\.self) })?.pids == [79])
    }

    // launchd starts an app's XPC services, and only the responsible app leads from one back to the app.
    @Test func quittingAlsoFindsTheServicesLaunchdHasStartedForAnAppSince() {
        let samples = [78, 79, 80].map { sample(pid: $0, name: "Editor", path: "/usr/local/bin/Editor", arguments: ["Editor"], cwd: nil) }
        let parents: [pid_t: [pid_t]] = [78: [1, 78], 79: [1, 78], 80: [1, 80]]
        #expect(AlertAction.quitTarget(in: scripts(samples), processIDs: [samples[0].id], parents: { parents[$0] ?? [] })?.pids == [78, 79])
    }

    // A second copy opened after the alert is listed first, so the group's main process is no longer the alerted one.
    @MainActor @Test func quittingAnAlertedAppLetsItSaveWhenASecondCopyIsOpen() throws {
        let copies = try [Sleeper.unbundledApp(), Sleeper.unbundledApp()]
        let samples = try copies.map { try $0.sample(path: "/Applications/Editor.app/Contents/MacOS/Editor") }
        let app = { (main: Int, members: [ProcessSample]) in
            AppGroup.fixture("bundle:editor", bundle: "/Applications/Editor.app", main: copies[main].pid, members.map { ($0, "Editor") })
        }
        let alerted = processIDs(rememberedFor: app(0, [samples[0]]))
        let target = try #require(AlertAction.quitTarget(in: app(1, samples.reversed()), processIDs: alerted))
        #expect(ProcessActions.perform(.quit, on: target).succeeded == 1)
        #expect(copies[0].quitItself(within: 3))
        #expect(copies[1].wasLeftAlone())
    }

    // A launcher that never collects its finished jobs leaves them in the process list. Here that is sleep, which takes over from the shell.
    @MainActor @Test func aFinishedJobItsLauncherNeverCollectedHasNothingToQuit() throws {
        let launcher = Process()
        let output = Pipe()
        launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        launcher.arguments = ["-c", "/bin/sleep 30 & echo $!; exec /bin/sleep 30"]
        launcher.standardOutput = output
        try launcher.run()
        defer { launcher.terminate() }
        let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let job = try running(#require(pid_t(line.trimmingCharacters(in: .whitespacesAndNewlines))), name: "sleep")
        kill(job.pid, SIGKILL)
        usleep(200_000)
        try #require(KernelProcessList.process(job.pid) != nil)
        let target = try #require(AlertAction.quitTarget(in: scripts([job]), processIDs: [job.id]))
        #expect(ProcessActions.perform(.quit, on: target).succeeded == 0)
    }

    @Test func alertsFromBeforeProcessesWereRememberedQuitNothing() {
        let process = sample(pid: 78, name: "python3", path: "/usr/bin/python3", arguments: ["python3", "job.py"], cwd: nil)
        #expect(AlertAction.quitTarget(in: scripts([process]), processIDs: []) == nil)
    }
}

@Suite struct AlertRequestTests {
    // macOS writes the request's identifier to the system log in clear, though it masks the title and body.
    @MainActor @Test func theIdentifierDoesNotNameTheProjectButStaysTheSame() {
        let identifier = { AlertMonitor.request(key: $0, group: nil, title: "app is working hard", body: "").identifier }
        let first = identifier("cpu:project:/Users/x/code/app")
        #expect(!["project", "Users", "code", "app"].contains { first.contains($0) })
        #expect(identifier("cpu:project:/Users/x/code/app") == first)
        #expect(identifier("memory:project:/Users/x/code/app") != first)
        #expect(identifier("cpu:project:/Users/x/code/api") != first)
    }
}

@Suite(.serialized) struct AlertDecisionTests {
    private func frame(at seconds: TimeInterval, cpu: Double, groupID: String = "bundle:com.example.runaway") -> Frame {
        var process = sample(pid: 77, name: "runaway", path: "/Applications/Runaway.app/Contents/MacOS/runaway", arguments: ["runaway"], cwd: nil)
        process.cpuPercent = cpu
        let group = AppGroup(
            id: groupID, name: "Runaway", kind: .apps, bundlePath: "/Applications/Runaway.app", runtime: nil, mainPid: 77,
            processes: [GroupedProcess(sample: process, title: "runaway", subtitle: nil)], metrics: Metrics(process), project: nil
        )
        return Frame(date: Date(timeIntervalSince1970: 1_000_000 + seconds), elapsed: 2, system: SystemSnapshot(), groups: [group], processCount: 1)
    }

    @MainActor @Test func firesOnlyAfterSustainedLoadAndRestartsAcrossGaps() {
        let alerts = AlertMonitor()
        let hold = AlertSettings.cpuMinutes * 60
        var fired: [String] = []
        for t in stride(from: 0.0, through: hold - 2, by: 2) { fired += alerts.evaluate(frame(at: t, cpu: 150), maxGap: 6) }
        #expect(fired.isEmpty)
        #expect(alerts.evaluate(frame(at: hold, cpu: 150), maxGap: 6) == ["cpu:bundle:com.example.runaway"])
        #expect(alerts.evaluate(frame(at: hold + 2, cpu: 150), maxGap: 6).isEmpty)
        #expect(alerts.recent.map(\.key) == ["cpu:bundle:com.example.runaway"])
        #expect(alerts.recent.first?.appName == "Runaway")

        let fresh = AlertMonitor()
        _ = fresh.evaluate(frame(at: 0, cpu: 150), maxGap: 6)
        #expect(fresh.evaluate(frame(at: hold + 600, cpu: 150), maxGap: 6).isEmpty)
    }

    private func memoryFrame(at seconds: TimeInterval, gigabytes: Double, thermal: ProcessInfo.ThermalState = .nominal) -> Frame {
        let base = frame(at: seconds, cpu: 1)
        var process = base.groups[0].processes[0].sample
        process.memoryBytes = UInt64(gigabytes * 1_073_741_824)
        let group = AppGroup(
            id: base.groups[0].id, name: "Runaway", kind: .apps, bundlePath: "/Applications/Runaway.app", runtime: nil, mainPid: 77,
            processes: [GroupedProcess(sample: process, title: "runaway", subtitle: nil)], metrics: Metrics(process), project: nil
        )
        var system = SystemSnapshot()
        system.thermal = thermal
        return Frame(date: base.date, elapsed: 2, system: system, groups: [group], processCount: 1)
    }

    @MainActor @Test func memoryTakenWhileAnAppLaunchesIsNotGrowth() {
        let alerts = AlertMonitor()
        var fired: [String] = []
        for t in stride(from: 0.0, through: 100, by: 2) { fired += alerts.evaluate(memoryFrame(at: t, gigabytes: 0.5 + t / 20), maxGap: 6) }
        for t in stride(from: 102.0, through: 900, by: 2) { fired += alerts.evaluate(memoryFrame(at: t, gigabytes: 5.5), maxGap: 6) }
        #expect(fired.isEmpty)
    }

    @MainActor @Test func steadyGrowthAfterLaunchFiresEvenAcrossAWindowBoundary() {
        let alerts = AlertMonitor()
        var fired: [String] = []
        for t in stride(from: 0.0, through: 200, by: 2) { fired += alerts.evaluate(memoryFrame(at: t, gigabytes: 1), maxGap: 6) }
        // 3.5 GB over about eight minutes, which crosses a five-minute bucket boundary on the way.
        for t in stride(from: 202.0, through: 680, by: 2) { fired += alerts.evaluate(memoryFrame(at: t, gigabytes: 1 + (t - 200) / 480 * 3.5), maxGap: 6) }
        #expect(fired == ["memory:bundle:com.example.runaway"])
    }

    @MainActor @Test func heatAlertFollowsTheSystemThermalState() {
        let alerts = AlertMonitor()
        var fired: [String] = []
        for t in stride(from: 0.0, through: 120, by: 2) { fired += alerts.evaluate(memoryFrame(at: t, gigabytes: 1, thermal: .fair), maxGap: 6) }
        #expect(fired.isEmpty)
        for t in stride(from: 122.0, through: 180, by: 2) { fired += alerts.evaluate(memoryFrame(at: t, gigabytes: 1, thermal: .serious), maxGap: 6) }
        #expect(fired.isEmpty)
        #expect(alerts.evaluate(memoryFrame(at: 182, gigabytes: 1, thermal: .serious), maxGap: 6) == ["heat"])
    }

    private func strainedFrame(at seconds: TimeInterval, pressure: MemoryPressure, swapUsed: UInt64) -> Frame {
        let base = frame(at: seconds, cpu: 1)
        var system = SystemSnapshot()
        system.pressure = pressure
        system.swapTotal = 20_000_000_000
        system.swapUsed = swapUsed
        return Frame(date: base.date, elapsed: 2, system: system, groups: base.groups, processCount: 1)
    }

    @MainActor @Test func warnsWhenSwapStaysHeavyUnderWarningPressure() {
        let alerts = AlertMonitor()
        var fired: [String] = []
        for t in stride(from: 0.0, through: 118, by: 2) { fired += alerts.evaluate(strainedFrame(at: t, pressure: .warning, swapUsed: 18_000_000_000), maxGap: 6) }
        #expect(fired.isEmpty)
        #expect(alerts.evaluate(strainedFrame(at: 120, pressure: .warning, swapUsed: 18_000_000_000), maxGap: 6) == ["pressure"])

        let light = AlertMonitor()
        for t in stride(from: 0.0, through: 300, by: 2) { #expect(light.evaluate(strainedFrame(at: t, pressure: .warning, swapUsed: 2_000_000_000), maxGap: 6).isEmpty) }
    }
}
