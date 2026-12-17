import AppKit
import SwiftUI

struct AssistantSettings: View {
    @AppStorage(MCPSettings.enabledKey) private var isEnabled = true
    @AppStorage(MCPSettings.actionsKey) private var allowsActions = false

    @State private var states: [Assistant: AssistantState] = [:]
    @State private var failure: String?
    @State private var busy: Assistant?

    private let connector = AssistantConnector(command: AssistantConnector.bundledCommand)

    var body: some View {
        Form {
            Section {
                Toggle("Let AI assistants use Herd", isOn: $isEnabled)
                    .onChange(of: isEnabled) { AppDelegate.mcpServer.configure(isEnabled: isEnabled) }
                Toggle("Let them quit and pause apps", isOn: $allowsActions)
                    .disabled(!isEnabled)
            } footer: {
                SettingsFooter("Assistants on this Mac can ask Herd what is using the CPU, memory, battery and ports. Nothing is shared over the network.")
            }
            Section {
                ForEach(Assistant.allCases) { assistant in
                    AssistantRow(assistant: assistant, state: states[assistant] ?? .disconnected, isBusy: busy == assistant) {
                        toggle(assistant)
                    }
                }
                .disabled(!isEnabled || busy != nil)
            } header: {
                Text("Connect")
            } footer: {
                SettingsFooter(failure ?? "Restart the assistant if it was already open.")
            }
            Section {
                LabeledContent("Command") {
                    HStack(spacing: Theme.itemSpacing) {
                        Text(connector.command ?? "Needs the built app")
                            .font(.metricSmall)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Button("Copy") { copyCommand() }
                            .disabled(connector.command == nil)
                    }
                }
            } header: {
                Text("Other apps")
            } footer: {
                SettingsFooter("Any app that supports MCP can connect by running this command.")
            }
            Section {
                LabeledContent("Terminal") {
                    Button("Copy Example") { copy(example: "top_apps --sort_by memory --limit 5") }
                        .disabled(connector.command == nil)
                }
                LabeledContent("Links") {
                    Button("Copy Example") { copyString("open \(HerdLink.scheme)://performance/cpu") }
                }
            } header: {
                Text("Scripts and shortcuts")
            } footer: {
                SettingsFooter(
                    "The same command answers scripts: give it a tool name and it prints JSON. Run it with help to see every tool. "
                        + "\(HerdLink.scheme):// links open a page of Herd from Shortcuts, Raycast or a terminal."
                )
            }
        }
        .task { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private func refresh() {
        states = Dictionary(uniqueKeysWithValues: Assistant.allCases.map { ($0, connector.state(for: $0)) })
    }

    // Quoted so the path survives a paste into a shell even when it has spaces.
    private func copyCommand() {
        guard let command = connector.command else { return }
        copyString("\"\(command)\"")
    }

    private func copy(example arguments: String) {
        guard let command = connector.command else { return }
        copyString("\"\(command)\" \(arguments)")
    }

    private func copyString(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // Claude Code's own command takes a second or two, so the change runs off the main thread.
    private func toggle(_ assistant: Assistant) {
        let isConnected = states[assistant] == .connected
        let connector = connector
        busy = assistant
        failure = nil
        Task {
            let problem = await Task.detached { () -> String? in
                do {
                    try isConnected ? connector.disconnect(assistant) : connector.connect(assistant)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            failure = problem
            busy = nil
            refresh()
        }
    }
}

private struct AssistantRow: View {
    let assistant: Assistant
    let state: AssistantState
    let isBusy: Bool
    let action: () -> Void

    var body: some View {
        LabeledContent(assistant.title) {
            HStack(spacing: Theme.itemSpacing) {
                if isBusy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: symbol)
                        .foregroundStyle(color)
                        .accessibilityHidden(true)
                    Text(title)
                        .foregroundStyle(.secondary)
                }
                if state != .notInstalled {
                    Button(buttonTitle, action: action)
                }
            }
        }
    }

    private var title: String {
        switch state {
        case .connected: "Connected"
        case .outdated: "Herd has moved"
        case .disconnected: "Not connected"
        case .notInstalled: "Not installed"
        }
    }

    private var buttonTitle: String {
        switch state {
        case .connected: "Disconnect"
        case .outdated: "Reconnect"
        case .disconnected, .notInstalled: "Connect"
        }
    }

    private var symbol: String {
        switch state {
        case .connected: "checkmark.circle.fill"
        case .outdated: "exclamationmark.triangle.fill"
        case .disconnected, .notInstalled: "circle.dashed"
        }
    }

    private var color: Color {
        switch state {
        case .connected: Theme.good
        case .outdated: Theme.warning
        case .disconnected, .notInstalled: Theme.neutral
        }
    }
}
