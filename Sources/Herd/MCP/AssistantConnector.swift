import Foundation
import HerdMCPKit

enum Assistant: String, CaseIterable, Identifiable, Sendable {
    case claude, claudeCode, cursor, codex

    var id: String { rawValue }

    var title: String {
        switch self {
        case .claude: "Claude"
        case .claudeCode: "Claude Code"
        case .cursor: "Cursor"
        case .codex: "Codex"
        }
    }
}

enum AssistantState: Equatable, Sendable {
    case notInstalled, disconnected, connected
    // Connected to a copy of Herd that has since moved, so the assistant would fail to start it.
    case outdated
}

enum AssistantError: LocalizedError, Equatable {
    case unreadableConfig(String)
    case missingTool
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .unreadableConfig(let name): "Herd left \(name) alone because it isn't valid JSON."
        case .missingTool: "This copy of Herd has no herd-mcp. Build it with scripts/build-app.sh."
        case .commandFailed(let output): output.isEmpty ? "Claude Code refused the change." : output
        }
    }
}

// Adds Herd to each assistant's own list of MCP servers, the same entry a user would otherwise type by hand.
struct AssistantConnector: Sendable {
    static let serverName = MCPToolCatalog.serverName
    private static let serversKey = "mcpServers"
    private static let codexHeader = "[mcp_servers.\(serverName)]"
    private static let codexSubtablePrefix = "[mcp_servers.\(serverName)."
    private static let claudeCodeLocations = [".local/bin/claude", ".claude/local/claude"]
    private static let systemLocations = ["/opt/homebrew/bin/claude", "/usr/local/bin/claude"]

    var home = FileManager.default.homeDirectoryForCurrentUser
    var command: String?

    static var bundledCommand: String? {
        guard let tool = Bundle.main.executableURL?.deletingLastPathComponent().appending(path: "herd-mcp", directoryHint: .notDirectory),
              FileManager.default.isExecutableFile(atPath: tool.path) else { return nil }
        return tool.path
    }

    func configURL(for assistant: Assistant) -> URL {
        switch assistant {
        case .claude: home.appending(path: "Library/Application Support/Claude/claude_desktop_config.json")
        case .claudeCode: home.appending(path: ".claude.json")
        case .cursor: home.appending(path: ".cursor/mcp.json")
        case .codex: home.appending(path: ".codex/config.toml")
        }
    }

    private func isInstalled(_ assistant: Assistant) -> Bool {
        let files = FileManager.default
        if assistant == .claudeCode { return files.fileExists(atPath: configURL(for: assistant).path) || claudeCodeTool != nil }
        return files.fileExists(atPath: configURL(for: assistant).deletingLastPathComponent().path)
    }

    var claudeCodeTool: String? {
        let candidates = Self.claudeCodeLocations.map { home.appending(path: $0).path } + Self.systemLocations
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func state(for assistant: Assistant) -> AssistantState {
        guard isInstalled(assistant) else { return .notInstalled }
        let data = try? Data(contentsOf: configURL(for: assistant))
        let saved = assistant == .codex
            ? Self.codexCommand(in: data.map { String(decoding: $0, as: UTF8.self) } ?? "")
            : Self.jsonCommand(in: data)
        guard let saved else { return .disconnected }
        return saved == command ? .connected : .outdated
    }

    func connect(_ assistant: Assistant) throws {
        guard let command else { throw AssistantError.missingTool }
        try apply(assistant, command: command)
    }

    func disconnect(_ assistant: Assistant) throws {
        try apply(assistant, command: nil)
    }

    private func apply(_ assistant: Assistant, command: String?) throws {
        let url = configURL(for: assistant)
        switch assistant {
        case .claudeCode:
            try runClaudeCode(command: command)
        case .codex:
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            try write(Data(Self.codexConfig(text, command: command).utf8), to: url)
        case .claude, .cursor:
            try write(Self.jsonConfig(try? Data(contentsOf: url), command: command, name: url.lastPathComponent), to: url)
        }
    }

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    // Claude Code rewrites ~/.claude.json while it runs, so the change goes through its own command instead of the file.
    private func runClaudeCode(command: String?) throws {
        guard let tool = claudeCodeTool else {
            throw AssistantError.commandFailed("Herd couldn't find the claude command. Copy the command below and add it yourself.")
        }
        _ = try? Self.run(tool, ["mcp", "remove", "--scope", "user", Self.serverName])
        guard let command else { return }
        try Self.run(tool, ["mcp", "add", "--scope", "user", Self.serverName, "--", command])
    }

    @discardableResult
    private static func run(_ tool: String, _ arguments: [String]) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw AssistantError.commandFailed(text) }
        return text
    }

    // MARK: JSON configs (Claude, Cursor, and reading Claude Code's)

    static func jsonCommand(in data: Data?) -> String? {
        guard let data, let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = root[serversKey] as? [String: Any], let entry = servers[serverName] as? [String: Any] else { return nil }
        return entry["command"] as? String ?? ""
    }

    // A missing or empty file becomes a new config; one that exists but doesn't parse is never overwritten.
    static func jsonConfig(_ data: Data?, command: String?, name: String) throws -> Data {
        var root: [String: Any] = [:]
        if let data, !data.allSatisfy({ $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\n") }) {
            guard let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw AssistantError.unreadableConfig(name) }
            root = parsed
        }
        var servers = root[serversKey] as? [String: Any] ?? [:]
        servers[serverName] = command.map { ["command": $0, "args": [String]()] as [String: Any] }
        root[serversKey] = servers
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    // MARK: Codex's TOML

    private static func isHerdHeader(_ line: Substring) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed == codexHeader || trimmed.hasPrefix(codexSubtablePrefix)
    }

    // Splits the config into Herd's own tables and everything else, which is left exactly as it was.
    private static func split(_ text: String) -> (herd: [Substring], rest: [Substring]) {
        var isInside = false
        var herd: [Substring] = []
        var rest: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("[") { isInside = isHerdHeader(line) }
            if isInside { herd.append(line) } else { rest.append(line) }
        }
        return (herd, rest)
    }

    static func codexCommand(in text: String) -> String? {
        let lines = split(text).herd
        guard !lines.isEmpty else { return nil }
        for line in lines {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, parts[0] == "command", parts[1].count >= 2 else { continue }
            return parts[1].dropFirst().dropLast().replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
        }
        return ""
    }

    static func codexConfig(_ text: String, command: String?) -> String {
        var result = split(text).rest.joined(separator: "\n")
        while result.hasSuffix("\n\n") { result.removeLast() }
        guard let command else { return result }
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        if !result.isEmpty && !result.hasSuffix("\n") { result += "\n" }
        return result + (result.isEmpty ? "" : "\n") + "\(codexHeader)\ncommand = \"\(escaped)\"\n"
    }
}
