import Darwin
import Foundation
import IOKit.pwr_mgt

enum ProcessResources {
    static func workingDirectory(_ pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return path.isEmpty ? nil : path
    }

    // Looks inside every process now, because a tick only reads the ports of dev tools. That takes too long to do each time.
    static func holders(of port: UInt16, among samples: [ProcessSample]) -> (pids: Set<pid_t>, unchecked: Int) {
        var pids: Set<pid_t> = []
        var unchecked = 0
        for sample in samples {
            guard let ports = listeningPorts(sample.pid) else {
                // One that has ended since the sample can't be read either, but it isn't holding anything.
                if errno == EPERM { unchecked += 1 }
                continue
            }
            if ports.contains(port) { pids.insert(sample.pid) }
        }
        return (pids, unchecked)
    }

    // Nil when the process has ended or macOS won't let Herd look, as with one another user runs.
    static func listeningPorts(_ pid: pid_t) -> [UInt16]? {
        let fdSize = MemoryLayout<proc_fdinfo>.stride
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return nil }
        let capacity = Int(bytes) / fdSize + 16
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        let filled = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard filled > 0 else { return [] }
        let ports = fds.prefix(Int(filled) / fdSize)
            .filter { $0.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) }
            .compactMap { listeningPort(pid: pid, fd: $0.proc_fd) }
        return Array(Set(ports)).sorted()
    }

    private static func listeningPort(pid: pid_t, fd: Int32) -> UInt16? {
        var info = socket_fdinfo()
        let size = Int32(MemoryLayout<socket_fdinfo>.size)
        guard proc_pidfdinfo(pid, fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
              info.psi.soi_kind == Int32(SOCKINFO_TCP) else { return nil }
        let tcp = info.psi.soi_proto.pri_tcp
        guard tcp.tcpsi_state == TSI_S_LISTEN else { return nil }
        return UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
    }

    static func sleepAssertions() -> [pid_t: [String]] {
        var unmanaged: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&unmanaged) == kIOReturnSuccess,
              let dictionary = unmanaged?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return [:] }
        var result: [pid_t: [String]] = [:]
        for (pid, assertions) in dictionary {
            let names = assertions.compactMap(preventsSleep)
            if !names.isEmpty { result[pid.int32Value] = names }
        }
        return result
    }

    private static let sleepPreventingTypes: Set<String> = [
        "PreventUserIdleSystemSleep", "PreventUserIdleDisplaySleep", "PreventSystemSleep", "NoIdleSleepAssertion", "NoDisplaySleepAssertion",
    ]

    private static func preventsSleep(_ assertion: [String: Any]) -> String? {
        guard let type = assertion["AssertType"] as? String, sleepPreventingTypes.contains(type) else { return nil }
        return (assertion["AssertName"] as? String) ?? type
    }
}
