# tmux-mcp

Clickable notification popups for agents running inside tmux. Any agent that
speaks MCP (OpenCode, Claude Code, ...) can call `tmux_notify` to show a popup
at the bottom-right of the user's current tmux pane; the user clicks **Jump** to
focus the agent's pane, or **Dismiss**. The renderer supports the mouse, so no
keyboard focus is stolen.

A companion OpenCode plugin auto-fires these popups on server events
(permission prompts, finished/failed turns).

```
╭──────────────────────────────────────╮
│ 1 active · j/k select · Enter jump · │
│ ▎ 1 ✖ ERROR · 19:04                  │
│   Build failed                       │
│   2 tests failed in pkgs/core        │
│   [↵ Jump to session]  [esc Dismiss] │
│                                      │
╰──────────────────────────────────────╯
```

## How it works

- **MCP server** (`tmux_mcp/server.py`, stdio) — three tools: `tmux_notify`,
  `tmux_dismiss`, `tmux_list_notifications`. Runs under `uv run`, which resolves
  the inline PEP 723 `mcp` dependency (needs Python ≥ 3.10; uv fetches one).
- **Renderer** (`tmux_mcp/renderer.py`) — spawned (detached) inside
  `tmux display-popup` over the client's active pane. It polls a state dir and
  redraws in place, so new notifications update the open popup instead of
  stacking new ones. Handles SGR mouse clicks + keys (`j/k` select, `Enter`/`1-9`
  jump, `Esc`/`d` dismiss, `q` dismiss all). Auto-dismisses items with a
  timeout; exits (closing the popup) when nothing is left.
- **State** — `~/.local/state/tmux-mcp/` (`notifications/*.json`,
  `popup.json`, `events.jsonl` audit log). Payloads travel via files, never tmux
  argv. One popup per client; one renderer at a time (supervised by pid).
- **CLI** (`tmux_mcp/notify_cli.py`, stdlib, Python 3.9+) — same operations as
  the MCP tools; used by the plugin and handy for scripts.
- **Plugin** (`plugin/tui.js`) — OpenCode TUI plugin (runs per TUI, so jump targets the right pane) that fires popups on
  `permission.asked` (sticky question), `permission.replied` (dismisses it),
  `session.execution.succeeded` (timed success), and
  `session.execution.failed`/`interrupted` (sticky error). Gated by the `auto`
  section of the shared config.

## Install

```sh
cd tmux-mcp
./install.sh
```

That seeds `~/.config/tmux-mcp/config.json`, installs the plugin to
`~/.config/opencode/plugins/tmux-notify/`, and registers the MCP server
globally with opencode. Restart the opencode service afterwards.

For other MCP clients, point them at:

```
uv run /path/to/tmux-mcp/tmux_mcp/server.py
```

e.g. Claude Code: `claude mcp add tmux -- uv run .../server.py`.

## Config (`~/.config/tmux-mcp/config.json`)

| key | default | meaning |
| --- | --- | --- |
| `default_timeout_ms` | `8000` | auto-dismiss delay when not sticky |
| `sticky_by_default` | `false` | popups stay until clicked |
| `max_notifications` | `5` | oldest dropped beyond this |
| `max_width` | `64` | popup width cap (columns) |
| `border` | `"rounded"` | tmux popup border style |
| `auto.permission_asked` | `{"enabled": true, "sticky": true}` | plugin: approval popups |
| `auto.turn_done` | `{"enabled": true, "timeout_ms": 5000}` | plugin: turn-finished popups |
| `auto.execution_failed` | `{"enabled": true, "sticky": true}` | plugin: error popups |

Edit and save; the plugin re-reads it per event.

## MCP tools

- `tmux_notify(title, body="", severity="info", timeout_ms?, sticky?, action_label?, tmux_pane?, id?)`
  — `severity`: `info|success|warning|error|question`. `sticky: true` keeps the
  popup until clicked. A stable `id` makes re-notifies update in place.
- `tmux_dismiss(id?)` — dismiss one (by id) or all.
- `tmux_list_notifications()` — active items + recent events.

## CLI

```sh
python3 tmux_mcp/notify_cli.py notify --title "Deploy done" --severity success \
  --body "staging is live" --sticky --id deploy-1
python3 tmux_mcp/notify_cli.py dismiss deploy-1
python3 tmux_mcp/notify_cli.py list
```

## Caveats

- One popup per tmux client, by design; all agents share it (cards stack
  inside). If two clients are attached, the popup goes to the client attached to
  the jump target's session, else the first client.
- Popup size is computed from the notifications present when it opens; while
  open it truncates overflow (`+N more`) rather than resizing. It re-sizes the
  next time it re-opens.
- The jump target defaults to the pane the user is currently viewing
  (the MCP server runs under the shared opencode service, so its own
  `$TMUX_PANE` is not the caller's); pass `tmux_pane` to override.
- Renderer requires tmux ≥ 3.3 (`display-popup`) with `set -g mouse on` for
  clicks. Keyboard fallbacks always work; `Esc`/`q` always dismiss.

## Dev notes

- `renderer.py --debug` prints button hit-rects as JSON on stderr (used by
  tests). `--width`/`--height` override the pty size; a non-tty stdin makes it
  run headless (input via pipe) — handy for testing without tmux.
- `tmux.py` maps clients → sessions/panes; jump = `switch-client` +
  `select-window` + `select-pane`.
