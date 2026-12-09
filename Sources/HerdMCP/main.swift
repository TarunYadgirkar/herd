import Foundation
import HerdMCPKit

// Speaks MCP over stdio for an AI app and passes each tool call to the running Herd app.
// It holds no data of its own, so it stays tiny and the app remains the only thing sampling the Mac.

struct AppConnection {
    private static let launchAttempts = 30
    private static let launchPoll: useconds_t = 500_000
    private static let replyTimeoutSeconds = 30

    private var fd: Int32 = -1
    private var reader: LineReader?

    mutating func call(_ request: ToolRequest) -> ToolResponse {
        guard let line = JSONLine.encode(request) else { return ToolResponse(text: "Herd couldn't encode the request.", isError: true) }
        // A second try covers Herd having been quit and reopened since the last call.
        for _ in 0..<2 {
            guard connect() else { break }
            if MCPSocket.writeAll(line, to: fd), let reply = reader?.next(), let response = try? JSONDecoder().decode(ToolResponse.self, from: reply) {
                return response
            }
            // Herd may still be working on a call that timed out, and sending it again could quit something twice.
            let timedOut = reader?.timedOut == true
            disconnect()
            if timedOut { return ToolResponse(text: "Herd took too long to answer. Check whether the call went through before trying again.", isError: true) }
        }
        return ToolResponse(text: "Herd isn't answering. Open Herd and check that assistants are allowed in Settings under Assistants.", isError: true)
    }

    private mutating func connect() -> Bool {
        if fd >= 0 { return true }
        if open() { return true }
        launchHerd()
        for _ in 0..<Self.launchAttempts {
            usleep(Self.launchPoll)
            if open() { return true }
        }
        return false
    }

    private mutating func open() -> Bool {
        // Tests point this at a socket of their own.
        let path = ProcessInfo.processInfo.environment["HERD_MCP_SOCKET"] ?? MCPSocket.path
        guard var address = MCPSocket.address(path: path) else { return false }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(descriptor, $0, size) }
        }
        // Anyone else answering on this path would be feeding the assistant text Herd never wrote.
        guard result == 0, MCPSocket.isOwnUser(descriptor) else {
            close(descriptor)
            return false
        }
        var timeout = timeval(tv_sec: Self.replyTimeoutSeconds, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        fd = descriptor
        reader = LineReader(fd: descriptor)
        return true
    }

    private mutating func disconnect() {
        if fd >= 0 { close(fd) }
        fd = -1
        reader = nil
    }

    // Opens the copy of Herd this tool ships inside when there is one, so an assistant never talks to a different build.
    private func launchHerd() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        let bundle = Bundle.main.bundleURL
        process.arguments = bundle.pathExtension == "app" ? ["-g", bundle.path] : ["-g", "-b", MCPSocket.appBundleID]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }
}

enum Server {
    static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    static let methodNotFound = -32601
    static let invalidParams = -32602

    static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    static func initialize(_ params: JSONValue?) -> JSONValue {
        let requested = params?["protocolVersion"]?.string
        let version = requested.flatMap { protocolVersions.contains($0) ? $0 : nil } ?? protocolVersions[1]
        return [
            "protocolVersion": .string(version),
            "capabilities": ["tools": [:]],
            "serverInfo": ["name": .string(MCPToolCatalog.serverName), "title": "Herd", "version": .string(Self.version)],
            "instructions": .string(MCPToolCatalog.instructions),
        ]
    }

    static func result(_ id: JSONValue, _ result: JSONValue) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    static func failure(_ id: JSONValue, code: Int, _ message: String) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .number(Double(code)), "message": .string(message)]]
    }

    static func callTool(_ params: JSONValue?, id: JSONValue, app: inout AppConnection) -> JSONValue {
        guard let name = params?["name"]?.string, MCPToolCatalog.tool(named: name) != nil else {
            return failure(id, code: invalidParams, "Herd has no tool with that name.")
        }
        let response = app.call(ToolRequest(tool: name, arguments: params?["arguments"] ?? [:]))
        return result(id, ["content": [["type": "text", "text": .string(response.text)]], "isError": .bool(response.isError)])
    }

    // Returns nil for notifications, which get no reply.
    static func respond(to message: JSONValue, app: inout AppConnection) -> JSONValue? {
        guard let id = message["id"], id != .null, let method = message["method"]?.string else { return nil }
        switch method {
        case "initialize": return result(id, initialize(message["params"]))
        case "ping": return result(id, [:])
        case "tools/list": return result(id, ["tools": .array(MCPToolCatalog.tools.map(\.definition))])
        case "tools/call": return callTool(message["params"], id: id, app: &app)
        default: return failure(id, code: methodNotFound, "Herd doesn't support \(method).")
        }
    }
}

signal(SIGPIPE, SIG_IGN)
var app = AppConnection()
while let line = readLine(strippingNewline: true) {
    guard !line.isEmpty, let message = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)) else { continue }
    guard let reply = Server.respond(to: message, app: &app), let data = JSONLine.encode(reply) else { continue }
    FileHandle.standardOutput.write(data)
}
