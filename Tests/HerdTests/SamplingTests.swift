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
        let child = try spawnBusyChild()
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
}

// Foundation's Process reaps its child as soon as it exits, so a zombie needs a child only this test waits for.
private func spawnBusyChild() throws -> pid_t {
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
    let path = "/usr/bin/yes"
    let arguments: [UnsafeMutablePointer<CChar>?] = [strdup(path), nil]
    defer { arguments.forEach { free($0) } }
    var pid: pid_t = 0
    let status = posix_spawn(&pid, path, &actions, nil, arguments, nil)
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
        // Two more seconds once local traffic shows up, so the other reader has listed every process too.
        while ticks < 20 {
            chatter.send(bytes: 100_000)
            try await Task.sleep(for: .milliseconds(100))
            if local.rates()[getpid()] != nil { ticks += 1 }
        }
        let rate = network.rates()[getpid()] ?? (0, 0)
        #expect(rate.inBps + rate.outBps < 100_000)
        #expect(try #require(local.rates()[getpid()]).outBps > 100_000)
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
