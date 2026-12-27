import Darwin
import Foundation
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

@Suite(.serialized) struct FirstSampleTests {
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
        _ = sampler.sample()
        let child = try spawnChild("/usr/bin/yes")
        var isReaped = false
        defer {
            if !isReaped {
                kill(child, SIGKILL)
                waitpid(child, nil, 0)
            }
        }
        try await Task.sleep(for: .milliseconds(600))
        let seen = try #require(sampler.sample().first { $0.pid == child })
        kill(child, SIGKILL)
        var exited = siginfo_t()
        #expect(waitid(P_PID, id_t(child), &exited, WEXITED | WNOWAIT) == 0)
        let zombieTick = DispatchTime.now().uptimeNanoseconds
        #expect(sampler.sample().contains { $0.pid == child })
        isReaped = waitpid(child, nil, 0) == child
        let parent = try #require(sampler.sample().first { $0.pid == getpid() })
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - zombieTick) / 1_000_000_000
        #expect(seen.cpuSeconds > 0.1)
        #expect(parent.cpuPercent < seen.cpuSeconds / elapsed * 100)
    }

    // A shell usually exits right after the program it ran, so both are gone by the next tick.
    @Test func cpuOfAChainThatEndsTogetherIsNotChargedToTheAppAboveItAgain() async throws {
        let sampler = ProcessSampler()
        let wrapper = try spawnChild("/bin/sh", "-c", "ulimit -t 20; /usr/bin/yes; true")
        let worker = try await sampleUntilBusy(sampler) { $0.ppid == wrapper }
        let charged = try cpuCharged(by: sampler) {
            kill(worker.pid, SIGKILL)
            #expect(waitpid(wrapper, nil, 0) == wrapper)
        }
        #expect(charged < worker.cpuSeconds / 2)
    }

    // Terminal starts each shell through login, which runs as root, so Herd can't read it without the helper.
    @Test(arguments: [false, true])
    func cpuBelowAProcessHerdCannotReadIsNotChargedAgain(outlivesItsChild: Bool) async throws {
        let unreadable: pid_t = 1 << 22
        var child: pid_t = 0
        var hidden: Set<pid_t> = []
        let sampler = ProcessSampler { buffer in
            let login = KernelProcess(pid: unreadable, ppid: getpid(), uid: 0, comm: "login", startTime: .distantPast, isStopped: false)
            return (KernelProcessList.all(reusing: &buffer) + [login]).filter { !hidden.contains($0.pid) }.map {
                guard $0.pid == child else { return $0 }
                return KernelProcess(pid: child, ppid: unreadable, uid: $0.uid, comm: $0.comm, startTime: $0.startTime, isStopped: $0.isStopped)
            }
        }
        child = try spawnChild("/usr/bin/yes")
        let worker = try await sampleUntilBusy(sampler) { $0.pid == child }
        if outlivesItsChild {
            hidden = [child]
            _ = sampler.sample()
        }
        let charged = try cpuCharged(by: sampler) {
            hidden = [child, unreadable]
            kill(child, SIGKILL)
            #expect(waitpid(child, nil, 0) == child)
        }
        #expect(charged < worker.cpuSeconds / 2)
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

// CPU seconds the next tick charges this process beyond what its own threads used.
private func cpuCharged(by sampler: ProcessSampler, whileEnding end: () throws -> Void) throws -> Double {
    let start = DispatchTime.now().uptimeNanoseconds
    let ownStart = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
    try end()
    let own = try #require(sampler.sample().first { $0.pid == getpid() })
    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
    return own.cpuPercent / 100 * elapsed - Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - ownStart) / 1_000_000_000
}

// Foundation's Process reaps its child as soon as it exits, so a zombie needs a child only this test waits for.
private func spawnChild(_ command: String...) throws -> pid_t {
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
    let arguments: [UnsafeMutablePointer<CChar>?] = command.map { strdup($0) } + [nil]
    defer { arguments.forEach { free($0) } }
    var pid: pid_t = 0
    let status = posix_spawn(&pid, command[0], &actions, nil, arguments, nil)
    guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: status) ?? .EAGAIN) }
    return pid
}
