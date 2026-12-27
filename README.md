# Herd

Native macOS Activity Monitor replacement (macOS 15+, universal arm64 + x86_64).

```bash
swift build
swift test
swiftlint lint --strict
./scripts/build-app.sh
./scripts/notarize.sh
```

## AI assistants (MCP)

Herd answers AI assistants over MCP, so Claude, Claude Code, Cursor or Codex can ask what is using the CPU, memory, battery or a port.

Open Herd's Settings, go to Assistants, and click Connect next to the assistant. Restart the assistant if it was already open.
Any other MCP app can connect by running this command as a stdio server:

```bash
/Applications/Herd.app/Contents/MacOS/herd-mcp
```

Read tools: `system_overview`, `battery_status`, `top_apps`, `get_app`, `find_processes`, `dev_projects`, `energy_today`, `history`, `other_macs`, `recent_alerts`.
Action tools, off until "Let them quit and pause apps" is on: `quit_app`, `pause_app`, `resume_app`, `stop_process`, `stop_leftovers`.

Herd listens on a Unix socket only your user can open. Nothing is shared over the network, and Herd hides the passwords, keys and tokens it recognizes in command lines and process titles before an assistant sees them.

## Scripts and links

`herd-mcp` also works as a command-line tool. Give it a tool name and options, and it prints the JSON answer:

```bash
herd=/Applications/Herd.app/Contents/MacOS/herd-mcp
$herd system_overview
$herd top_apps --sort_by memory --limit 5
$herd find_processes --port 3000 | jq '.processes[0].pid'
$herd list     # every tool and its options
```

It exits 0 on success, 1 when Herd answers with an error, and 2 for a usage mistake.

`herdapp://` links open a page of Herd from Shortcuts, Raycast, Alfred or a terminal:
`herdapp://processes`, `herdapp://projects`, `herdapp://history`, `herdapp://performance/<cpu|memory|gpu|network|disk|energy|sensors|battery>`,
and `herdapp://app/<name>` to select an app. For example, `open herdapp://performance/battery`.
