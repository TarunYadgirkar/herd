import Darwin
import Foundation

enum ProcessIntrospection {
    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t

    private static let responsibleFn: ResponsibleFn? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: ResponsibleFn.self)
    }()

    private static let pathBufferSize = 4 * Int(MAXPATHLEN)
    private static let maxArguments = 64

    static func executablePath(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: pathBufferSize)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return "" }
        return String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func responsiblePid(_ pid: pid_t) -> pid_t {
        guard let responsibleFn, pid > 0 else { return pid }
        let responsible = responsibleFn(pid)
        return responsible > 0 ? responsible : pid
    }

    // Unix sockets count as well as ports, because a helper in the background often serves later sessions through one.
    static func isListening(_ pid: pid_t) -> Bool {
        sockets(pid).contains { Int32($0.soi_options) & SO_ACCEPTCONN != 0 || isUDPServer($0) }
    }

    // UDP has no listening state. A server picks its own port and has no peer; macOS picks the port of an ordinary client.
    private static func isUDPServer(_ socket: socket_info) -> Bool {
        guard socket.soi_protocol == IPPROTO_UDP, socket.soi_kind == SOCKINFO_IN else { return false }
        let udp = socket.soi_proto.pri_in
        return udp.insi_lport != 0 && udp.insi_fport == 0 && Int32(bitPattern: udp.insi_flags) & INP_ANONPORT == 0
    }

    static func hasNetworkSocket(_ pid: pid_t) -> Bool {
        sockets(pid).contains { $0.soi_family == AF_INET || $0.soi_family == AF_INET6 }
    }

    private static func sockets(_ pid: pid_t) -> some Sequence<socket_info> {
        openDescriptors(pid).lazy.compactMap { fd in
            guard fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) else { return nil }
            var info = socket_fdinfo()
            let infoSize = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, infoSize) == infoSize else { return nil }
            return info.psi
        }
    }

    private static func openDescriptors(_ pid: pid_t) -> ArraySlice<proc_fdinfo> {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride)
        let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, size)
        guard filled > 0 else { return [] }
        return fds.prefix(Int(filled) / stride)
    }

    static func openFilePaths(_ pid: pid_t) -> [String] {
        openDescriptors(pid).compactMap { fd in
            guard fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) else { return nil }
            var info = vnode_fdinfowithpath()
            let infoSize = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, infoSize) == infoSize else { return nil }
            return withUnsafeBytes(of: info.pvip.vip_path) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        }
    }

    static func argumentBufferSize() -> Int {
        var argMax: Int32 = 0
        var size = MemoryLayout<Int32>.size
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        guard sysctl(&mib, 2, &argMax, &size, nil, 0) == 0, argMax > 0 else { return 0 }
        return Int(argMax)
    }

    static func arguments(_ pid: pid_t, buffer: inout [UInt8]) -> [String] {
        guard pid > 0, let raw = procArgs(pid, buffer: &buffer), raw.count > MemoryLayout<Int32>.size else { return [] }
        let argc = raw.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        var index = MemoryLayout<Int32>.size
        while index < raw.count && raw[index] != 0 { index += 1 }
        while index < raw.count && raw[index] == 0 { index += 1 }
        var result: [String] = []
        let limit = min(argc, maxArguments)
        while index < raw.count && result.count < limit {
            let start = index
            while index < raw.count && raw[index] != 0 { index += 1 }
            result.append(String(decoding: raw[start..<index], as: UTF8.self))
            index += 1
        }
        return result
    }

    private static func procArgs(_ pid: pid_t, buffer: inout [UInt8]) -> ArraySlice<UInt8>? {
        guard !buffer.isEmpty else { return nil }
        var length = buffer.count
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        guard sysctl(&mib, 3, &buffer, &length, nil, 0) == 0 else { return nil }
        return buffer.prefix(length)
    }
}
