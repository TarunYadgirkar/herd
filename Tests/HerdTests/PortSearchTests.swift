import Darwin
import Foundation
import HerdMCPKit
import Testing
@testable import Herd

private func snapshot(of pids: pid_t..., savedPorts: [UInt16] = []) throws -> MCPSnapshot {
    var samples = ProcessSampler().sample().filter { pids.contains($0.pid) }
    try #require(samples.count == pids.count)
    // The table only tracks ports for dev tools, so an app or a part of macOS arrives here with none.
    for index in samples.indices { samples[index].listeningPorts = savedPorts }
    let group = AppGroup(
        id: "test", name: "Test", kind: .background, bundlePath: nil, runtime: nil,
        mainPid: nil, processes: samples.map { GroupedProcess(sample: $0, title: $0.name, subtitle: nil) }, metrics: Metrics(), project: nil
    )
    return MCPSnapshot(system: SystemSnapshot(), groups: [group], ledger: ActivityLedger(), processCount: samples.count)
}

private func listenOnAnyPort() throws -> (socket: Int32, port: UInt16) {
    let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let status = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(socket, $0, length) | listen(socket, 1) | getsockname(socket, $0, &length)
        }
    }
    guard status == 0 else { throw POSIXError(.EADDRNOTAVAIL) }
    return (socket, UInt16(bigEndian: address.sin_port))
}

@Suite struct PortSearchTests {
    @Test(arguments: [0, 5_000])
    func findsAPortHeldByAProcessTheTableDoesNotTrack(openFiles: Int) throws {
        var limit = rlimit()
        getrlimit(RLIMIT_NOFILE, &limit)
        limit.rlim_cur = max(limit.rlim_cur, 8_192)
        setrlimit(RLIMIT_NOFILE, &limit)
        let files = (0..<openFiles).map { _ in open("/dev/null", O_RDONLY) }
        defer { files.forEach { close($0) } }
        #expect(!files.contains(-1))
        let (socket, port) = try listenOnAnyPort()
        defer { close(socket) }
        let state = try snapshot(of: getpid())
        let found = try MCPReadTools.findProcesses(state, arguments: ["port": .number(Double(port))])
        guard case .array(let processes)? = found["processes"] else { Issue.record("no processes"); return }
        #expect(processes.map { $0["pid"] } == [.number(Double(getpid()))])
        #expect(try MCPReadTools.findProcesses(state, arguments: ["port": 1])["matches"] == 0)
        #expect(try MCPReadTools.findProcesses(state, arguments: ["port": 1])["note"] == nil)
    }

    @Test func saysWhenAProcessCouldNotBeChecked() throws {
        let found = try MCPReadTools.findProcesses(try snapshot(of: 1), arguments: ["port": 1])
        #expect(found["matches"] == 0)
        #expect(found["note"]?.string?.contains("can't check 1 process") == true)
    }

    @Test func doesNotSayAHeldPortMayBeInUse() throws {
        let (socket, port) = try listenOnAnyPort()
        defer { close(socket) }
        let found = try MCPReadTools.findProcesses(
            try snapshot(of: getpid(), 1), arguments: ["port": .number(Double(port)), "query": "no such name"]
        )
        #expect(found["matches"] == 0)
        #expect(found["note"] == nil)
    }

    @Test func anEndedProcessNeitherHoldsAPortNorCountsAsUnchecked() throws {
        let ended = Process()
        ended.executableURL = URL(fileURLWithPath: "/bin/sleep")
        ended.arguments = ["60"]
        try ended.run()
        let state = try snapshot(of: ended.processIdentifier, savedPorts: [1])
        ended.terminate()
        ended.waitUntilExit()
        let found = try MCPReadTools.findProcesses(state, arguments: ["port": 1])
        #expect(found["matches"] == 0)
        #expect(found["note"] == nil)
    }
}
