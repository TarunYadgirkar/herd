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
    case unusualCodexConfig

    var errorDescription: String? {
        switch self {
        case .unreadableConfig(let name): "Herd left \(name) alone because it isn't valid JSON."
        case .missingTool: "This copy of Herd has no herd-mcp. Build it with scripts/build-app.sh."
        case .commandFailed(let output): output.isEmpty ? "Claude Code refused the change." : output
        case .unusualCodexConfig: "Herd left Codex's config alone because it sets up Herd in a form Herd can't edit safely. Copy the command below instead."
        }
    }
}

// Adds Herd to each assistant's own list of MCP servers, the same entry a user would otherwise type by hand.
struct AssistantConnector: Sendable {
    static let serverName = MCPToolCatalog.serverName
    private static let serversKey = "mcpServers"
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
            try write(Data(try Self.codexConfig(text, command: command).utf8), to: url)
        case .claude, .cursor:
            try write(Self.jsonConfig(try? Data(contentsOf: url), command: command, name: url.lastPathComponent), to: url)
        }
    }

    // An atomic write swaps in a new file, which would turn a config symlinked from a dotfiles folder into a stray copy
    // and could loosen a private file's permissions, so the real file is written and its mode put back.
    private func write(_ data: Data, to url: URL) throws {
        let files = FileManager.default
        let target = url.resolvingSymlinksInPath()
        try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let mode = (try? files.attributesOfItem(atPath: target.path))?[.posixPermissions]
        try data.write(to: target, options: .atomic)
        if let mode { try? files.setAttributes([.posixPermissions: mode], ofItemAtPath: target.path) }
    }

    // Claude Code rewrites ~/.claude.json while it runs, so the change goes through its own command instead of the file.
    private func runClaudeCode(command: String?) throws {
        guard let tool = claudeCodeTool else {
            throw AssistantError.commandFailed("Herd couldn't find the claude command. Copy the command below and add it yourself.")
        }
        let remove = ["mcp", "remove", "--scope", "user", Self.serverName]
        guard let command else {
            try Self.run(tool, remove)
            return
        }
        let previous = Self.jsonCommand(in: try? Data(contentsOf: configURL(for: .claudeCode)))
        let add = { (path: String) -> Void in _ = try Self.run(tool, ["mcp", "add", "--scope", "user", Self.serverName, "--", path]) }
        guard previous != nil else {
            try add(command)
            return
        }
        // Claude Code won't replace an entry, so the old one is removed first and put back if the new one is refused.
        try Self.run(tool, remove)
        do {
            try add(command)
        } catch {
            if let previous, !previous.isEmpty { try? add(previous) }
            throw error
        }
    }

    private static let toolTimeout: TimeInterval = 20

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
        // A claude that stops to ask something would otherwise hold the Connect button forever.
        DispatchQueue.global().asyncAfter(deadline: .now() + toolTimeout) { if process.isRunning { process.terminate() } }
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

    private enum CodexLine {
        case herdTable, herdSubtable, otherTable, dottedHerdKey, other
    }

    private static let codexTable = "[mcp_servers.\(serverName)]"
    private static let codexKey = "mcp_servers.\(serverName)"

    // Codex accepts spaces and quotes around the names, so they are dropped before comparing.
    private static func classify(_ line: Substring) -> CodexLine {
        let compact = line.filter { !$0.isWhitespace && $0 != "\"" && $0 != "'" }
        if compact.hasPrefix("[") {
            let header = compact.prefix { $0 != "#" }
            if header == codexTable { return .herdTable }
            return header.hasPrefix(codexSubtablePrefix) ? .herdSubtable : .otherTable
        }
        return compact.hasPrefix(codexKey + ".") || compact.hasPrefix(codexKey + "=") ? .dottedHerdKey : .other
    }

    private static func isCommandLine(_ line: Substring) -> Bool {
        let compact = line.filter { !$0.isWhitespace }
        return compact.hasPrefix("command=")
    }

    // The text between the first quote and the quote that closes it, so a trailing comment is ignored.
    private static func quotedValue(_ line: Substring) -> String? {
        guard let open = line.firstIndex(of: "\"") else { return nil }
        var value = ""
        var isEscaped = false
        for character in line[line.index(after: open)...] {
            if isEscaped {
                value.append(character)
                isEscaped = false
            } else if character == "\\" {
                isEscaped = true
            } else if character == "\"" {
                return value
            } else {
                value.append(character)
            }
        }
        return nil
    }

    static func codexCommand(in text: String) -> String? {
        var table = CodexLine.other
        var found = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let kind = classify(line)
            if kind == .dottedHerdKey { return "" }
            if kind != .other { table = kind }
            guard table == .herdTable else { continue }
            found = true
            if kind == .other, isCommandLine(line) { return quotedValue(line) ?? "" }
        }
        return found ? "" : nil
    }

    // Connecting changes only the command line of Herd's table, so anything the user added to it stays.
    // Disconnecting removes the table and its subtables. Everything else is left exactly as it was.
    static func codexConfig(_ text: String, command: String?) throws -> String {
        let escaped = try command.map(tomlString)
        var table = CodexLine.other
        var kept: [Substring] = []
        var hasTable = false
        var wroteCommand = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let kind = classify(line)
            guard kind != .dottedHerdKey else { throw AssistantError.unusualCodexConfig }
            if kind != .other { table = kind }
            let isHerd = table == .herdTable || table == .herdSubtable
            guard let escaped else {
                if !isHerd { kept.append(line) }
                continue
            }
            if kind == .herdTable {
                guard !hasTable else { throw AssistantError.unusualCodexConfig }
                hasTable = true
            }
            if table == .herdTable, kind == .other, isCommandLine(line) {
                if !wroteCommand { kept.append("command = \(escaped)") }
                wroteCommand = true
            } else {
                kept.append(line)
            }
        }
        var result = kept.joined(separator: "\n")
        guard let escaped else {
            while result.hasSuffix("\n\n") { result.removeLast() }
            return result
        }
        if hasTable && wroteCommand { return result }
        if hasTable { return insertCommand(escaped, into: kept) }
        while result.hasSuffix("\n\n") { result.removeLast() }
        if !result.isEmpty && !result.hasSuffix("\n") { result += "\n" }
        return result + (result.isEmpty ? "" : "\n") + "\(codexTable)\ncommand = \(escaped)\n"
    }

    private static func insertCommand(_ escaped: String, into lines: [Substring]) -> String {
        var lines = lines
        if let header = lines.firstIndex(where: { classify($0) == .herdTable }) {
            lines.insert("command = \(escaped)", at: header + 1)
        }
        return lines.joined(separator: "\n")
    }

    private static func tomlString(_ value: String) throws -> String {
        guard !value.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { throw AssistantError.missingTool }
        return "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
