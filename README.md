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

Read tools: `system_overview`, `battery_status`, `top_apps`, `get_app`, `find_processes`, `dev_projects`, `energy_today`, `history`, `other_macs`.
Action tools, off until "Let them quit and pause apps" is on: `quit_app`, `pause_app`, `resume_app`, `stop_process`, `stop_leftovers`.

Herd listens on a Unix socket only your user can open. Nothing is shared over the network, and command lines have secrets removed before an assistant sees them.
