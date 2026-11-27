#!/bin/sh
# tmux-mcp installer: seeds shared config, installs the opencode plugin,
# and registers the MCP server globally with opencode. Safe to re-run.
set -e

REPO="$(cd "$(dirname "$0")" && pwd)"
CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
CONFIG_DIR="$CONFIG_HOME/tmux-mcp"

# 1. Seed the shared config (never clobber an existing one).
if [ ! -f "$CONFIG_DIR/config.json" ]; then
  mkdir -p "$CONFIG_DIR"
  cat > "$CONFIG_DIR/config.json" <<'EOF'
{
  "default_timeout_ms": 8000,
  "sticky_by_default": false,
  "max_notifications": 5,
  "position": "bottom-right",
  "max_width": 64,
  "border": "rounded",
  "auto": {
    "permission_asked": { "enabled": true, "sticky": true },
    "turn_done": { "enabled": true, "timeout_ms": 5000 },
    "execution_failed": { "enabled": true, "sticky": true }
  }
}
EOF
  echo "wrote $CONFIG_DIR/config.json"
else
  echo "config already exists at $CONFIG_DIR/config.json (left untouched)"
fi

# 2. Record the CLI path so the opencode plugin can find it.
echo "$REPO/tmux_mcp/notify_cli.py" > "$CONFIG_DIR/cli-path"

# 3. Install the auto-notify plugin for opencode.
PLUGIN_DIR="$CONFIG_HOME/opencode/plugins/tmux-notify"
mkdir -p "$PLUGIN_DIR"
rm -f "$PLUGIN_DIR/index.js"  # old server-side plugin (wrong TMUX_PANE)
cp "$REPO/plugin/tui.js" "$PLUGIN_DIR/tui.js"
cp "$REPO/plugin/package.json" "$PLUGIN_DIR/package.json"
echo "installed plugin to $PLUGIN_DIR"

# 4. Register the MCP server with opencode (global).
if command -v opencode >/dev/null 2>&1; then
  UV="$(command -v uv || echo "$HOME/.local/bin/uv")"
  if "$UV" --version >/dev/null 2>&1; then
    opencode mcp add tmux --global -- "$UV" run "$REPO/tmux_mcp/server.py" \
      && echo "registered MCP server 'tmux' with opencode (global)" \
      || echo "note: 'tmux' may already be registered; check with: opencode mcp list"
  else
    echo "warning: uv not found; register manually with:"
    echo "  opencode mcp add tmux --global -- uv run $REPO/tmux_mcp/server.py"
  fi
else
  echo "opencode not on PATH; to register the MCP server run:"
  echo "  opencode mcp add tmux --global -- uv run $REPO/tmux_mcp/server.py"
fi

echo
echo "Done. Restart the opencode service (or start a new session) to load the plugin"
echo "and the MCP server, then try:  opencode run 'use the tmux tool to notify me'"
