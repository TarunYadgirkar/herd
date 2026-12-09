import Foundation

// herd-mcp and the Herd app exchange one JSON line per tool call over a Unix socket only the user can open.
public struct ToolRequest: Codable, Sendable, Equatable {
    public var tool: String
    public var arguments: JSONValue

    public init(tool: String, arguments: JSONValue) {
        self.tool = tool
        self.arguments = arguments
    }
}

public struct ToolResponse: Codable, Sendable, Equatable {
    public var text: String
    public var isError: Bool

    public init(text: String, isError: Bool = false) {
        self.text = text
        self.isError = isError
    }
}

public enum MCPSocket {
    public static let appBundleID = "com.tarunyadgirkar.herd"
    public static let maxLineBytes = 1 << 20

    public static var directory: URL {
        URL.applicationSupportDirectory.appending(path: "Herd", directoryHint: .isDirectory)
    }

    public static var path: String {
        directory.appending(path: "mcp.sock", directoryHint: .notDirectory).path
    }

    // Nil when the path doesn't fit sockaddr_un, which holds about 100 bytes.
    public static func address(path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
        }
        return address
    }

    public static func isOwnUser(_ fd: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == getuid()
    }

    public static func peerPid(_ fd: Int32) -> pid_t? {
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { return nil }
        return pid
    }

    public static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let sent = write(fd, raw.baseAddress?.advanced(by: offset), raw.count - offset)
                if sent < 0 && errno == EINTR { continue }
                guard sent > 0 else { return false }
                offset += sent
            }
            return true
        }
    }
}

// Reads newline-ended messages from a descriptor, refusing any line longer than the cap.
public struct LineReader {
    private let fd: Int32
    private let maxBytes: Int
    private var buffer = Data()
    // True when the last read gave up waiting rather than finding the other side gone.
    public private(set) var timedOut = false

    public init(fd: Int32, maxBytes: Int = MCPSocket.maxLineBytes) {
        self.fd = fd
        self.maxBytes = maxBytes
    }

    public mutating func next() -> Data? {
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            if let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = buffer[buffer.startIndex..<newline]
                buffer = Data(buffer[buffer.index(after: newline)...])
                return Data(line)
            }
            guard buffer.count <= maxBytes else { return nil }
            let count = read(fd, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else {
                timedOut = count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)
                return nil
            }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }
}
