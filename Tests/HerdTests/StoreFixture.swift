import Darwin
import Foundation
import Testing
@testable import Herd

// A real process, so a test can see which ones an action reached.
final class Sleeper {
    private let process = Process()

    init() throws {
        process.executableURL = URL(filePath: "/bin/sleep")
        process.arguments = ["60"]
        try process.run()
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
    static func fixture(_ id: String, bundle: String? = nil, project: String? = nil, main: pid_t? = nil, _ members: [(ProcessSample, String)]) -> AppGroup {
        let processes = members.map { GroupedProcess(sample: $0.0, title: $0.1, subtitle: nil) }
        return AppGroup(
            id: id, name: id, kind: bundle == nil ? .background : .apps, bundlePath: bundle, runtime: project == nil ? nil : .node,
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

    // Publishes as it would with a window open, without starting the samplers an open window turns on.
    func show(_ groups: [AppGroup], cpu: Double = 0, at date: Date = Date(), forced: Bool = false) {
        var system = SystemSnapshot()
        system.cpuUser = cpu
        apply(Frame(date: date, elapsed: 2, system: system, groups: groups, processCount: groups.reduce(0) { $0 + $1.processes.count }), recordsHistory: !forced)
        publishDetail()
    }
}
