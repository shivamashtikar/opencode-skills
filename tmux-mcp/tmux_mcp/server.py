# /// script
# requires-python = ">=3.10"
# dependencies = ["mcp>=1.2.0,<2"]
# ///
"""tmux-mcp MCP server: tmux popup notifications for any MCP client.

Run with: uv run server.py (uv resolves the inline dependencies above).
"""
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import core  # noqa: E402

from mcp.server.fastmcp import FastMCP  # noqa: E402

mcp = FastMCP("tmux")


@mcp.tool()
def tmux_notify(
    title: str,
    body: str = "",
    severity: str = "info",
    timeout_ms: int | None = None,
    sticky: bool | None = None,
    action_label: str | None = None,
    tmux_pane: str | None = None,
    id: str | None = None,
) -> str:
    """Show a notification popup at the bottom-right of the user's tmux pane.

    Use this whenever the user should look at or act on something: permission
    prompts, finished turns, errors, long-running task checkpoints.

    Args:
        title: Short heading, one line.
        body: Optional details explaining the state and what to do; newlines allowed.
        severity: One of "info", "success", "warning", "error", "question"
            ("question" = waiting for the user's input).
        timeout_ms: Auto-remove after this many milliseconds; 0 = keep until clicked.
        sticky: If true, stay until the user clicks (overrides timeout_ms and defaults).
        action_label: Label for the jump button, e.g. "Jump to review".
        tmux_pane: tmux pane id (like %12) the popup's jump button should focus;
            defaults to the pane the user is currently viewing.
        id: Stable notification id; notifying again with the same id replaces
            the previous popup content (good for updating a status in place).

    Returns JSON: {id, client, jump, timeout_ms, active_count} or {error, id}.
    """
    # This server is spawned by the shared opencode service, so its own
    # TMUX_PANE is the service's pane, not the caller's. Default to the pane
    # the user is looking at right now.
    if not tmux_pane:
        tmux_pane = core.tmux.active_pane((core.tmux.default_client() or {}).get("tty", ""))
    result = core.notify(
        title=title,
        body=body,
        severity=severity,
        timeout_ms=timeout_ms,
        sticky=sticky,
        action_label=action_label,
        tmux_pane=tmux_pane,
        notification_id=id,
    )
    return json.dumps(result)


@mcp.tool()
def tmux_dismiss(id: str | None = None) -> str:
    """Dismiss popup notifications: the one with this id, or all of them.

    Args:
        id: Notification id to dismiss; omit to dismiss all active notifications.

    Returns JSON: {dismissed, ids} or {error}.
    """
    return json.dumps(core.dismiss(id))


@mcp.tool()
def tmux_list_notifications() -> str:
    """List active notifications and the recent shown/jumped/dismissed event log.

    Returns JSON: {notifications, events, popup_running}.
    """
    return json.dumps(core.status())


if __name__ == "__main__":
    mcp.run()
