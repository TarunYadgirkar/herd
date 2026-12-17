import Foundation

// herd-mcp doubles as a command-line tool, so scripts, shell prompts and automations can read Herd
// over the same socket as assistants: `herd-mcp top_apps --sort_by memory --limit 5` prints JSON.
public enum MCPCommandLine {
    public enum Command: Equatable, Sendable {
        case serve
        case help
        case listTools
        case call(ToolRequest)
    }

    public struct UsageError: Error, Equatable, Sendable {
        public let message: String
    }

    public static func parse(_ arguments: [String]) throws(UsageError) -> Command {
        guard let first = arguments.first else { return .serve }
        switch first {
        case "help", "-h", "--help": return .help
        case "list", "tools", "--list": return .listTools
        case "serve", "--stdio": return .serve
        default: break
        }
        guard let tool = MCPToolCatalog.tool(named: first) else {
            throw UsageError(message: "Herd has no tool named \(first). Run `herd-mcp list` to see them.")
        }
        return .call(ToolRequest(tool: tool.name, arguments: .object(try options(Array(arguments.dropFirst()), for: tool))))
    }

    // Takes `--name value`, `--name=value`, a bare `--flag` for true, and `--json '{...}'` for anything else.
    static func options(_ words: [String], for tool: MCPTool) throws(UsageError) -> [String: JSONValue] {
        var fields: [String: JSONValue] = [:]
        var index = 0
        while index < words.count {
            let word = words[index]
            guard word.hasPrefix("--"), word.count > 2 else { throw UsageError(message: "Expected an option like --limit 5, got \(word).") }
            var name = String(word.dropFirst(2))
            var value: String?
            if let equals = name.firstIndex(of: "=") {
                value = String(name[name.index(after: equals)...])
                name = String(name[..<equals])
            } else if index + 1 < words.count, !words[index + 1].hasPrefix("--") {
                index += 1
                value = words[index]
            }
            index += 1
            if name == "json" {
                guard let value, case .object(let extra)? = try? JSONDecoder().decode(JSONValue.self, from: Data(value.utf8)) else {
                    throw UsageError(message: "--json needs a JSON object, like --json '{\"limit\": 5}'.")
                }
                fields.merge(extra) { _, new in new }
                continue
            }
            let key = name.replacingOccurrences(of: "-", with: "_")
            fields[key] = value.map { typed($0, as: tool.propertyType(key)) } ?? .bool(true)
        }
        return fields
    }

    static func typed(_ text: String, as type: String?) -> JSONValue {
        switch type {
        case "integer", "number": if let number = Double(text) { return .number(number) }
        case "boolean":
            switch text.lowercased() {
            case "true", "yes", "1": return .bool(true)
            case "false", "no", "0": return .bool(false)
            default: break
            }
        default: break
        }
        return .string(text)
    }

    public static var usage: String {
        let names = MCPToolCatalog.tools.filter { $0.effect == .read }.map(\.name).joined(separator: ", ")
        return """
            herd-mcp: ask the running Herd app about this Mac.

              herd-mcp                       Serve MCP over stdio (what AI assistants run)
              herd-mcp list                  List every tool and its options
              herd-mcp <tool> [--option v]   Call one tool and print its JSON answer

            Read tools: \(names)

            Examples:
              herd-mcp system_overview
              herd-mcp top_apps --sort_by memory --limit 5
              herd-mcp find_processes --port 3000
              herd-mcp history --range 24h | jq '.cpu'

            Exit status is 0 on success, 1 when Herd answers with an error, 2 for a usage mistake.
            """
    }

    public static var toolList: String {
        MCPToolCatalog.tools.map { tool in
            let options = tool.propertyNames.map { name in
                let type = tool.propertyType(name) ?? "string"
                return tool.required.contains(name) ? "--\(name) <\(type)>" : "[--\(name) <\(type)>]"
            }
            let marker = tool.effect == .read ? "" : "  (changes the Mac; needs actions allowed in Settings)"
            return "\(([tool.name] + options).joined(separator: " "))\(marker)\n    \(tool.description)"
        }
        .joined(separator: "\n\n")
    }
}
