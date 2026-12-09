import Darwin
import Foundation
import HerdMCPKit
import os

// Answers tool calls from herd-mcp on a Unix socket in Herd's own folder. Nothing listens on the network:
// the folder and socket are closed to other users, and a caller running as anyone else is hung up on.
final class MCPSocketServer: @unchecked Sendable {
    typealias Handler = @Sendable (ToolRequest, pid_t?) async -> ToolResponse

    private static let log = Logger(subsystem: "com.tarunyadgirkar.herd", category: "mcp")
    private static let backlog: Int32 = 8
    private static let maxConnections = 32
    private static let sendTimeoutSeconds = 10
    private static let busyRetryDelay: useconds_t = 100_000
    private static let folderPermissions: mode_t = 0o700
    private static let socketPermissions: mode_t = 0o600

    private final class Reply: @unchecked Sendable {
        var value = ToolResponse(text: "Herd didn't answer.", isError: true)
    }

    private let path: String
    private let handler: Handler
    private let queue = DispatchQueue(label: "com.tarunyadgirkar.herd.mcp-server")
    private let lock = NSLock()
    private var source: DispatchSourceRead?
    private var connections = 0

    init(path: String = MCPSocket.path, handler: @escaping Handler) {
        self.path = path
        self.handler = handler
    }

    var isListening: Bool { lock.withLock { source != nil } }

    func configure(isEnabled: Bool) {
        lock.withLock {
            if isEnabled, source == nil {
                source = listen()
            } else if !isEnabled {
                source?.cancel()
                source = nil
            }
        }
    }

    private func listen() -> DispatchSourceRead? {
        let folder = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        guard chmod(folder, Self.folderPermissions) == 0, var address = MCPSocket.address(path: path) else {
            Self.log.error("Could not prepare the folder for the assistant socket")
            return nil
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        // A socket file left by a copy of Herd that crashed would otherwise make bind fail for good.
        unlink(path)
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) }
        }
        guard bound == 0, chmod(path, Self.socketPermissions) == 0, Darwin.listen(fd, Self.backlog) == 0,
              fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else {
            Self.log.error("Could not listen for assistants: \(String(cString: strerror(errno)), privacy: .public)")
            close(fd)
            return nil
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let path = path
        let inode = Self.inode(path)
        source.setEventHandler { [weak self] in self?.acceptPending(on: fd) }
        // Cancelling is asynchronous, so by now the path may belong to a newer listener, or to another copy of Herd.
        source.setCancelHandler {
            close(fd)
            if inode != nil, Self.inode(path) == inode { unlink(path) }
        }
        source.resume()
        return source
    }

    private static func inode(_ path: String) -> ino_t? {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_ino : nil
    }

    private func acceptPending(on listener: Int32) {
        while true {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else {
                // Out of descriptors: the source would fire again at once, so wait for some to free up.
                if errno == EMFILE || errno == ENFILE { usleep(Self.busyRetryDelay) }
                return
            }
            guard MCPSocket.isOwnUser(fd), reserveConnection() else {
                close(fd)
                continue
            }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: Self.sendTimeoutSeconds, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
            // herd-mcp keeps its connection open for a whole assistant session and is idle for most of it,
            // so each one waits on its own thread rather than holding a shared worker.
            Thread.detachNewThread { [weak self] in
                self?.serve(fd)
                close(fd)
                self?.releaseConnection()
            }
        }
    }

    private func reserveConnection() -> Bool {
        lock.withLock {
            guard connections < Self.maxConnections else { return false }
            connections += 1
            return true
        }
    }

    private func releaseConnection() {
        lock.withLock { connections -= 1 }
    }

    private func serve(_ fd: Int32) {
        var reader = LineReader(fd: fd)
        let caller = MCPSocket.peerPid(fd)
        while let line = reader.next() {
            guard let request = try? JSONDecoder().decode(ToolRequest.self, from: line) else { return }
            let reply = Reply()
            let done = DispatchSemaphore(value: 0)
            let handler = handler
            Task {
                reply.value = await handler(request, caller)
                done.signal()
            }
            done.wait()
            guard let data = JSONLine.encode(reply.value), MCPSocket.writeAll(data, to: fd) else { return }
        }
    }
}
