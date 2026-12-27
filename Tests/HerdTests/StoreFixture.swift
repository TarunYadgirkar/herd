import AppKit
import Foundation
import Testing
@testable import Herd

// A real process, so a test can see which ones an action reached.
final class Sleeper {
    private let process = Process()

    init(_ executable: String = "/bin/sleep", _ arguments: [String] = ["60"]) throws {
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        try process.run()
    }

    // A program macOS counts as an app although it has no bundle. It has no window and no Dock icon.
    static func unbundledApp() throws -> Sleeper {
        let script = "ObjC.import('AppKit'); $.NSApplication.sharedApplication.setActivationPolicy(1); $.NSApp.run"
        let app = try Sleeper("/usr/bin/osascript", ["-l", "JavaScript", "-e", script])
        let deadline = Date().addingTimeInterval(10)
        while NSRunningApplication(processIdentifier: app.pid)?.activationPolicy != .accessory, Date() < deadline { usleep(10_000) }
        try #require(NSRunningApplication(processIdentifier: app.pid)?.activationPolicy == .accessory)
        return app
    }

    deinit {
        process.terminationHandler = nil
        kill(process.processIdentifier, SIGKILL)
    }

    var pid: pid_t { process.processIdentifier }

    func sample(name: String = "node", cpu: Double = 0) throws -> ProcessSample {
        let kernel = try #require(KernelProcessList.process(pid))
        return .fixture(pid: pid, name: name, start: kernel.startTime, cpu: cpu)
    }

    // Signals land a moment after the action returns.
    func exits(within seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while process.isRunning, Date() < deadline { usleep(10_000) }
        return !process.isRunning
    }

    // Ends the process with a signal macOS delivers after any Quit or Force Quit, so one of those sent earlier shows as the cause.
    func wasLeftAlone() -> Bool {
        kill(pid, SIGUSR2)
        return exits(within: 2) && process.terminationStatus == SIGUSR2
    }

    var isStopped: Bool { KernelProcessList.process(pid)?.isStopped == true }
}

extension ProcessSample {
    static func fixture(pid: pid_t, name: String = "node", start: Date = Date(timeIntervalSince1970: 1), cpu: Double = 0) -> ProcessSample {
        ProcessSample(
            id: "\(pid)@\(start.timeIntervalSince1970)", pid: pid, ppid: 1, responsiblePid: pid, uid: getuid(), name: name,
            path: "/usr/local/bin/\(name)", arguments: [name], startTime: start, cpuPercent: cpu, memoryBytes: 1_000_000, energyWatts: 0,
            diskReadBps: 0, diskWriteBps: 0, netInBps: 0, netOutBps: 0, gpuPercent: 0, threads: 1, isApproximate: false, isSuspended: false
        )
    }
}

extension AppGroup {
    static func fixture(_ id: String, bundle: String? = nil, project: String? = nil, runtime: Runtime? = nil, main: pid_t? = nil, _ members: [(ProcessSample, String)]) -> AppGroup {
        let processes = members.map { GroupedProcess(sample: $0.0, title: $0.1, subtitle: nil) }
        return AppGroup(
            id: id, name: id, kind: bundle == nil ? .background : .apps, bundlePath: bundle, runtime: project == nil ? runtime : .node,
            mainPid: main, processes: processes, metrics: processes.reduce(Metrics()) { $0 + Metrics($1.sample) }, project: project
        )
    }
}

@MainActor
extension MonitorStore {
    // History goes to a folder of its own, never the one the installed Herd writes.
    static func fixture() -> MonitorStore {
        MonitorStore(archive: HistoryArchive(directory: FileManager.default.temporaryDirectory.appending(path: "herd-\(UUID().uuidString)")))
    }

    // The mode is saved for the next store, so it is put back before another test makes one.
    func use(_ mode: PowerMode) {
        let saved = UserDefaults.standard.string(forKey: PowerMode.key)
        powerMode = mode
        UserDefaults.standard.set(saved, forKey: PowerMode.key)
    }

    // Publishes as it would with a window open, without starting the samplers an open window turns on.
    func show(_ groups: [AppGroup], cpu: Double = 0, at date: Date = Date(), forced: Bool = false) {
        var system = SystemSnapshot()
        system.cpuUser = cpu
        apply(Frame(date: date, elapsed: 2, system: system, groups: groups, processCount: groups.reduce(0) { $0 + $1.processes.count }), recordsHistory: !forced)
        publishDetail()
    }
}
