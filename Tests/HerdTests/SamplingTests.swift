import Darwin
import Foundation
import HerdHelperKit
import Testing
@testable import Herd

@Suite struct SeriesTests {
    @Test func keepsTheNewestValuesInOrderOnceFull() {
        var series = Series(capacity: 3)
        for value in 1...5 { series.append(Double(value)) }
        #expect(series.values == [3, 4, 5])
        #expect(series.latest == 5)
        #expect(series.peak == 5)
    }

    @Test func resizingKeepsTheNewestValues() {
        var series = Series(capacity: 4)
        for value in 1...6 { series.append(Double(value)) }
        series.resize(to: 2)
        #expect(series.values == [5, 6])
        series.resize(to: 5)
        series.append(7)
        #expect(series.values == [5, 6, 7])
        #expect(series.capacity == 5)
    }

    @Test func emptySeriesReadsZero() {
        let series = Series(capacity: 10)
        #expect(series.values.isEmpty)
        #expect(series.latest == 0)
        #expect(series.peak == 0)
    }
}

@Suite struct FirstSampleTests {
    @Test func countsCPUOfAProcessOnTheFirstTickItIsSeen() async throws {
        let sampler = ProcessSampler()
        _ = sampler.sample()
        let busy = Process()
        busy.executableURL = URL(fileURLWithPath: "/usr/bin/yes")
        busy.standardOutput = FileHandle.nullDevice
        try busy.run()
        defer { busy.terminate() }
        try await Task.sleep(for: .milliseconds(400))
        let seen = try #require(sampler.sample().first { $0.pid == busy.processIdentifier })
        #expect(seen.cpuPercent > 5)
    }

    // The kernel adds a child's whole CPU time to its parent when the parent reaps it, however long it sat as a zombie.
    @Test func cpuOfAChildReapedAfterATickAsAZombieIsNotChargedToItsParentAgain() async throws {
        let sampler = ProcessSampler()
        let child = try spawnChild("/usr/bin/yes")
        var isReaped = false
        defer {
            if !isReaped {
                kill(child, SIGKILL)
                waitpid(child, nil, 0)
            }
        }
        let worker = try await sampleUntilBusy(sampler) { $0.pid == child }
        kill(child, SIGKILL)
        var exited = siginfo_t()
        #expect(waitid(P_PID, id_t(child), &exited, WEXITED | WNOWAIT) == 0)
        let zombieTick = sampler.sample()
        #expect(zombieTick.contains { $0.pid == child })
        let before = try #require(zombieTick.first { $0.pid == getpid() })
        let start = try #require(sampler.readAt)
        isReaped = waitpid(child, nil, 0) == child
        let after = try #require(sampler.sample().first { $0.pid == getpid() })
        let elapsed = Double(try #require(sampler.readAt) - start) / 1_000_000_000
        let ownUse = after.cpuSeconds - before.cpuSeconds
        #expect(after.cpuPercent / 100 * elapsed - ownUse < worker.cpuSeconds / 2)
    }

    // A shell usually exits right after the program it ran, so both are gone by the next tick.
    @Test func cpuOfAChainThatEndsTogetherIsNotChargedToTheAppAboveItAgain() async throws {
        let app = try QuietApp(running: "/bin/sh -c '/usr/bin/yes; true'")
        let sampler = ProcessSampler()
        let worker = try await sampleUntilBusy(sampler) { $0.ppid == app.children[0] }
        let charged = try cpuCharged(to: app, by: sampler) {
            kill(worker.pid, SIGKILL)
            app.waitUntilChildrenAreReaped()
        }
        #expect(charged < worker.cpuSeconds / 2)
    }

    enum Moment { case listTaken, parentRead, childRead }

    // The parent has a child's CPU as soon as it reaps it, which can be at any point after the list was taken. The older of the
    // two children is read before the younger one.
    @Test(arguments: [Moment.listTaken, .parentRead, .childRead])
    func cpuOfChildrenThatEndDuringATickIsNotChargedAgain(moment: Moment) async throws {
        let app = try QuietApp(running: "/usr/bin/yes", "/usr/bin/yes")
        var isEnding = false
        func pass(_ current: Moment) {
            guard isEnding, current == moment else { return }
            app.endChildren()
            isEnding = false
        }
        let sampler = ProcessSampler(listProcesses: { buffer in
            let list = KernelProcessList.all(reusing: &buffer)
            pass(.listTaken)
            // Children first, so that only the sampler's own order reads the parent before them.
            return list.sorted { $0.startTime > $1.startTime }
        }, readUsage: { pid, usage in
            if pid == app.pid { pass(.parentRead) }
            if pid == app.children[1] { pass(.childRead) }
            return proc_pid_rusage(pid, RUSAGE_INFO_V6, usage)
        })
        let worker = try await sampleUntilBusy(sampler) { $0.pid == app.children[1] }
        #expect(try cpuCharged(to: app, by: sampler) { isEnding = true } < worker.cpuSeconds / 2)
        #expect(try cpuCharged(to: app, by: sampler) {} < worker.cpuSeconds / 2)
        #expect(!isEnding)
    }

    // Terminal starts each shell through login, which runs as root. Herd can't read it without the helper, and the helper
    // doesn't say what its children used.
    @Test(arguments: [false, true], [false, true])
    func cpuBelowARootProcessIsNotChargedAgain(outlivesItsChild: Bool, isHelperOn: Bool) async throws {
        let root = try StandInRootProcess()
        let sampler = root.sampler(isHelperOn: isHelperOn)
        let worker = try await sampleUntilBusy(sampler) { $0.pid == root.child }
        if outlivesItsChild {
            root.isChildListed = false
            _ = sampler.sample()
        }
        let charged = try cpuCharged(to: root.app, by: sampler, whileEnding: root.end)
        #expect(charged < worker.cpuSeconds / 2)
    }

    // With sudo make, most compilers come and go between ticks, so Herd never sees them.
    @Test(arguments: [false, true])
    func cpuHerdMissedBelowARootProcessIsNotChargedAllAtOnce(isHelperOn: Bool) async throws {
        let root = try StandInRootProcess()
        let sampler = root.sampler(isHelperOn: isHelperOn)
        root.isChildListed = false
        let worker = try await sampleUntilBusy(ProcessSampler()) { $0.pid == root.child }
        _ = sampler.sample()
        let charged = try cpuCharged(to: root.app, by: sampler, whileEnding: root.end)
        #expect(charged < worker.cpuSeconds / 2)
    }

    // A build ends hundreds of processes a second, and ps runs as root, so a tick often lists one it can't read.
    @Test(arguments: [1 << 22, 1])
    func aBriefProcessHerdCannotReadDoesNotHideWhatOthersUsed(brief: pid_t) async throws {
        let app = try QuietApp(running: "/usr/bin/yes")
        let worker = try await sampleUntilBusy(ProcessSampler()) { $0.pid == app.children[0] }
        var isListed = true
        let sampler = ProcessSampler(listProcesses: { buffer in
            let others = KernelProcessList.all(reusing: &buffer).filter { $0.pid != worker.pid && $0.pid != brief }
            guard isListed else { return others }
            return others + [KernelProcess(pid: brief, ppid: app.pid, uid: 0, comm: "ps", startTime: Date(), isStopped: false)]
        }, helperUsage: { _ in nil })
        _ = sampler.sample()
        let charged = try cpuCharged(to: app, by: sampler) {
            isListed = false
            app.endChildren()
        }
        #expect(charged > worker.cpuSeconds / 4)
    }

    // npm starts as "node …/bin/npx", then calls itself npm, then names the package it runs, which can take a slow download.
    @Test(arguments: [(age: 0.0, argument: "server"), (age: 3_600, argument: "npx")])
    func followsAProcessThatRenamesItself(age: TimeInterval, argument: String) async throws {
        var child: pid_t = 0
        let started = Date().addingTimeInterval(-age)
        let sampler = ProcessSampler { buffer in
            KernelProcessList.all(reusing: &buffer).map {
                guard $0.pid == child else { return $0 }
                return KernelProcess(pid: child, ppid: $0.ppid, uid: $0.uid, comm: $0.comm, startTime: started, isStopped: $0.isStopped)
            }
        }
        child = try spawnChild("/usr/bin/ruby", "-e", "sleep 1; $0 = 'npm exec demo'; sleep 60", argument)
        defer {
            kill(child, SIGKILL)
            waitpid(child, nil, 0)
        }
        var names: [String] = []
        for _ in 0..<100 where names.last?.hasPrefix("npm exec demo") != true {
            names.append(try #require(sampler.sample().first { $0.pid == child }?.arguments.first))
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(names.first == "/usr/bin/ruby")
        #expect(names.last?.hasPrefix("npm exec demo") == true)
    }

    @Test func timeSpentWaitingForAReadingCountsTowardsItsRate() async throws {
        var stall: TimeInterval = 0
        let sampler = ProcessSampler { buffer in
            Thread.sleep(forTimeInterval: stall)
            return KernelProcessList.all(reusing: &buffer)
        }
        let child = try spawnChild("/usr/bin/yes")
        defer {
            kill(child, SIGKILL)
            waitpid(child, nil, 0)
        }
        let before = try await sampleUntilBusy(sampler) { $0.pid == child }
        let firstRead = try #require(sampler.readAt)
        stall = 2
        let after = try #require(sampler.sample().first { $0.pid == child })
        let elapsed = Double(try #require(sampler.readAt) - firstRead) / 1_000_000_000
        let used = after.cpuSeconds - before.cpuSeconds
        // The daily totals multiply the rate by this elapsed time, so together they have to give back what was used.
        #expect(abs(after.cpuPercent / 100 * elapsed - used) < used / 10)
    }

    @Test func aStalledTickDoesNotLowerWhatTheNextNewProcessUsed() async throws {
        var stall: TimeInterval = 2
        let sampler = ProcessSampler(listProcesses: { buffer in
            Thread.sleep(forTimeInterval: stall)
            return KernelProcessList.all(reusing: &buffer)
        })
        _ = sampler.sample()
        let firstRead = try #require(sampler.readAt)
        stall = 0
        let child = try spawnChild("/usr/bin/yes")
        defer {
            kill(child, SIGKILL)
            waitpid(child, nil, 0)
        }
        try await Task.sleep(for: .seconds(1))
        let new = try #require(sampler.sample().first { $0.pid == child })
        let elapsed = Double(try #require(sampler.readAt) - firstRead) / 1_000_000_000
        #expect(new.cpuSeconds > 0)
        #expect(abs(new.cpuPercent / 100 * elapsed - new.cpuSeconds) < new.cpuSeconds / 10)
    }
}

// An app that does nothing itself while its children work. This test process would do as the parent, but what all the tests use
// would blur what Herd charges it for a child.
private final class QuietApp {
    let pid: pid_t
    let children: [pid_t]

    init(running commands: String...) throws {
        // Ending with true keeps the shell from turning into sleep, which would clear the CPU its children used.
        let script = commands.map { "\($0) & " }.joined() + "wait; sleep 60; true"
        let app = try spawnChild("/bin/sh", "-c", "exec 2>/dev/null; ulimit -t 20; " + script)
        pid = app
        var started: [pid_t] = []
        for _ in 0..<5_000 where started.count < commands.count {
            usleep(1_000)
            started = Self.children(of: app)
        }
        children = started
        try #require(children.count == commands.count)
    }

    deinit {
        for process in Self.children(of: pid) + [pid] { kill(process, SIGKILL) }
        waitpid(pid, nil, 0)
    }

    private static func children(of pid: pid_t) -> [pid_t] {
        var buffer: [kinfo_proc] = []
        return KernelProcessList.all(reusing: &buffer).filter { $0.ppid == pid }.sorted { $0.startTime < $1.startTime }.map(\.pid)
    }

    func endChildren() {
        children.forEach { kill($0, SIGKILL) }
        waitUntilChildrenAreReaped()
    }

    func waitUntilChildrenAreReaped() {
        while children.contains(where: { KernelProcessList.process($0) != nil }) { usleep(500) }
    }
}

// Puts launchd, which only root can read, between an app and its child, as login or sudo would be.
private final class StandInRootProcess {
    private static let pid: pid_t = 1
    private let startTime = Date()
    private var hasEnded = false
    let app: QuietApp
    var child: pid_t { app.children[0] }
    var isChildListed = true

    init() throws {
        app = try QuietApp(running: "/usr/bin/yes")
    }

    func sampler(isHelperOn: Bool) -> ProcessSampler {
        ProcessSampler(listProcesses: list) { _ in
            guard isHelperOn else { return nil }
            let usage = RawUsage(
                pid: Self.pid, cpuTicks: 0, energyNanojoules: 0, idleWakeups: 0, diskRead: 0, diskWrite: 0, footprint: 0, threads: 1
            )
            return ([Self.pid: usage], DispatchTime.now().uptimeNanoseconds)
        }
    }

    func end() {
        hasEnded = true
        app.endChildren()
    }

    private func list(_ buffer: inout [kinfo_proc]) -> [KernelProcess] {
        KernelProcessList.all(reusing: &buffer).compactMap {
            switch $0.pid {
            case Self.pid where !hasEnded:
                KernelProcess(pid: $0.pid, ppid: app.pid, uid: $0.uid, comm: $0.comm, startTime: startTime, isStopped: false)
            case child where !hasEnded && isChildListed:
                KernelProcess(pid: child, ppid: Self.pid, uid: $0.uid, comm: $0.comm, startTime: $0.startTime, isStopped: false)
            case Self.pid, child: nil
            default: $0
            }
        }
    }
}

@Test func aSlowGPUReadCountsTowardsItsRate() {
    let sampler = GPUSampler()
    let second: UInt64 = 1_000_000_000
    #expect(sampler.rates([1: .init(nanos: 0, readAt: 0)], startedAt: 0).isEmpty)
    // Asked for after 1 s, but the registry only answered 4 s later.
    #expect(sampler.rates([1: .init(nanos: 4 * second, readAt: 5 * second)], startedAt: second)[1] == 80)
}

// Reading a process while the kernel is halfway through counting its I/O has returned 18446744073709535232 bytes written.
@Test func writtenBytesCaughtMidwayAreNotAHugeNumber() {
    #expect(ProcessSampler.bytesWritten(18_446_744_073_709_535_232) == 0)
    #expect(ProcessSampler.bytesWritten(16_384) == 16_384)
}

// A busy Mac can keep a new process waiting, so this goes by the CPU time it got rather than by the clock.
private func sampleUntilBusy(_ sampler: ProcessSampler, _ matches: (ProcessSample) -> Bool) async throws -> ProcessSample {
    var latest: ProcessSample?
    for _ in 0..<200 where (latest?.cpuSeconds ?? 0) < 1 {
        try await Task.sleep(for: .milliseconds(100))
        latest = sampler.sample().first(where: matches)
    }
    return try #require(latest)
}

// CPU seconds the next tick charges the app.
private func cpuCharged(to app: QuietApp, by sampler: ProcessSampler, whileEnding end: () -> Void) throws -> Double {
    let start = try #require(sampler.readAt)
    end()
    let sample = try #require(sampler.sample().first { $0.pid == app.pid })
    return sample.cpuPercent / 100 * Double(try #require(sampler.readAt) - start) / 1_000_000_000
}

// Foundation's Process reaps its child as soon as it exits, so a zombie needs a child only this test waits for.
private func spawnChild(_ command: String...) throws -> pid_t {
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
    // Otherwise the child also gets the files and terminals other tests have open, and keeps them open.
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
    let arguments: [UnsafeMutablePointer<CChar>?] = command.map { strdup($0) } + [nil]
    defer { arguments.forEach { free($0) } }
    var pid: pid_t = 0
    let status = posix_spawn(&pid, command[0], &actions, &attributes, arguments, nil)
    guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: status) ?? .EAGAIN) }
    return pid
}

@Suite struct DiskImageTests {
    // The SSD is busy with other work too, so the quietest of three rounds is the one that counts.
    @Test func readsFromADiskImageAreNotCountedAsDiskReads() throws {
        let device = try hdiutil(["attach", "-nomount", "ram://131072"])
        defer { _ = try? hdiutil(["detach", device]) }
        let file = open(device.replacingOccurrences(of: "/dev/disk", with: "/dev/rdisk"), O_RDONLY)
        defer { close(file) }
        let size = 1 << 26
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: Int(getpagesize()))
        defer { buffer.deallocate() }
        let counted = (0..<3).map { _ in
            let sampler = SystemSampler()
            _ = sampler.sample()
            let start = ContinuousClock.now
            for _ in 0..<16 { #expect(pread(file, buffer, size, 0) == size) }
            return sampler.sample().diskReadBps * ((ContinuousClock.now - start) / .seconds(1))
        }
        #expect(try #require(counted.min()) < Double(size * 8))
    }

    private func hdiutil(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@Suite struct NetworkSamplerTests {
    @Test(.timeLimit(.minutes(1))) func trafficInsideThisMacIsNotAnAppsNetworkUse() async throws {
        let network = NetworkSampler(interval: 1)
        let local = NetworkSampler(.local, interval: 1)
        network.start()
        local.start()
        defer {
            network.stop()
            local.stop()
        }
        let chatter = try LocalChatter()
        var ticks = 0
        // The highest readings, because a busy Mac can hold this test up long enough for one to miss the traffic.
        var highest = (network: 0.0, local: 0.0)
        // Two more seconds once local traffic shows up, so the other reader has listed every process too.
        while ticks < 20 {
            chatter.send(bytes: 100_000)
            try await Task.sleep(for: .milliseconds(100))
            let rate = network.rates()[getpid()] ?? (0, 0)
            highest.network = max(highest.network, rate.inBps + rate.outBps)
            guard let localRate = local.rates()[getpid()] else { continue }
            highest.local = max(highest.local, localRate.outBps)
            ticks += 1
        }
        #expect(highest.network < 100_000)
        #expect(highest.local > 100_000)
    }

    // nettop's readings pile up while Herd can't run, and then arrive all at once.
    @Test func readingsThatArriveTogetherKeepTheirOwnInterval() {
        let network = NetworkSampler(interval: 5)
        for total in [0, 0, 500_000, 1_000_000] {
            network.consumeLocked(Data(",bytes_in,bytes_out,\nupload.7,0,\(total),\n".utf8))
        }
        #expect(network.rates()[7]?.outBps == 100_000)
    }

    // script can be stopped before its command owns the terminal script made for it, and nettop and top never leave a dead one.
    @Test(arguments: [NetworkSampler().arguments(), TopStream().arguments()])
    func aReaderDoesNotStartOnADeadTerminal(arguments: [String]) throws {
        var (script, terminal): (Int32, Int32) = (0, 0)
        try #require(openpty(&script, &terminal, nil, nil, nil) == 0)
        close(script)
        let command = Array(arguments.dropFirst(2))
        let reader = Process()
        reader.executableURL = URL(filePath: command[0])
        reader.arguments = Array(command.dropFirst())
        reader.standardInput = FileHandle(fileDescriptor: terminal, closeOnDealloc: true)
        reader.standardOutput = reader.standardInput
        reader.standardError = FileHandle.nullDevice
        try reader.run()
        defer { kill(reader.processIdentifier, SIGKILL) }
        let deadline = Date().addingTimeInterval(5)
        while reader.isRunning, Date() < deadline { usleep(10_000) }
        #expect(!reader.isRunning)
    }

    @Test func aServerOnlyThisMacTalksToStillCountsAsActive() throws {
        let extras = ProcessExtras(localNetwork: [getpid(): (inBps: 2_000, outBps: 0)])
        var seen = try #require(ProcessSampler().sample(extras: extras).first { $0.pid == getpid() })
        seen.cpuPercent = 0
        #expect(seen.netInBps + seen.netOutBps == 0)
        #expect(ActivityLedger.isActive(seen))
    }
}

// A socket that sends to itself over 127.0.0.1, so its bytes never reach a network.
private final class LocalChatter {
    private let socket = Darwin.socket(AF_INET, SOCK_DGRAM, 0)

    init() throws {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let status = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socket, $0, length) | getsockname(socket, $0, &length) | connect(socket, $0, length)
            }
        }
        guard status == 0 else { throw POSIXError(.EADDRNOTAVAIL) }
    }

    deinit { close(socket) }

    func send(bytes: Int) {
        var packet = [UInt8](repeating: 0, count: 1_000)
        for _ in 0..<(bytes / packet.count) {
            Darwin.send(socket, packet, packet.count, 0)
            recv(socket, &packet, packet.count, 0)
        }
    }
}
