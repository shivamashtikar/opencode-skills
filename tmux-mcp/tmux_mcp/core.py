"""Shared core for tmux-mcp: config, state, payloads, popup supervision.

Stdlib only, Python 3.9+.

State layout (XDG_STATE_HOME/tmux-mcp by default):

    notifications/*.json   active notification payloads (atomic writes)
    popup.json            {pid, client, started} for the running popup
    events.jsonl          shown / jumped / dismissed / expired audit log
"""

import json
import os
import re
import subprocess
import sys
import textwrap
import time

import tmux

STATE_HOME = os.environ.get("XDG_STATE_HOME") or os.path.join(os.path.expanduser("~"), ".local", "state")
CONFIG_HOME = os.environ.get("XDG_CONFIG_HOME") or os.path.join(os.path.expanduser("~"), ".config")

STATE_DIR = os.path.join(STATE_HOME, "tmux-mcp")
CONFIG_DIR = os.path.join(CONFIG_HOME, "tmux-mcp")
CONFIG_PATH = os.path.join(CONFIG_DIR, "config.json")
NOTIFICATIONS_DIR = os.path.join(STATE_DIR, "notifications")
EVENTS_PATH = os.path.join(STATE_DIR, "events.jsonl")
POPUP_PATH = os.path.join(STATE_DIR, "popup.json")
RENDERER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "renderer.py")

SEVERITIES = ("info", "success", "warning", "error", "question")
# Rank for choosing the popup border color; higher wins.
SEVERITY_RANK = {"info": 0, "success": 1, "warning": 2, "question": 3, "error": 4}
SEVERITY_COLOR = {
    "info": "colour39",
    "success": "colour46",
    "warning": "colour214",
    "question": "colour201",
    "error": "colour196",
}

DEFAULT_CONFIG = {
    "default_timeout_ms": 8000,
    "sticky_by_default": False,
    "max_notifications": 5,
    "position": "bottom-right",
    "max_width": 64,
    "border": "rounded",
    "auto": {
        "permission_asked": {"enabled": True, "sticky": True},
        "turn_done": {"enabled": True, "timeout_ms": 5000},
        "execution_failed": {"enabled": True, "sticky": True},
    },
}


def load_config() -> dict:
    config = json.loads(json.dumps(DEFAULT_CONFIG))
    try:
        with open(CONFIG_PATH) as fh:
            user = json.load(fh)
    except (OSError, ValueError):
        return config
    if isinstance(user, dict):
        _merge(config, user)
    return config


def _merge(base: dict, override: dict) -> None:
    for key, value in override.items():
        if isinstance(value, dict) and isinstance(base.get(key), dict):
            _merge(base[key], value)
        else:
            base[key] = value


def ensure_dirs() -> None:
    os.makedirs(NOTIFICATIONS_DIR, exist_ok=True)


def sanitize_id(value: str) -> str:
    return re.sub(r"[^A-Za-z0-9._-]", "_", str(value))[:120]


def notification_path(notification_id: str) -> str:
    return os.path.join(NOTIFICATIONS_DIR, notification_id + ".json")


def read_notifications() -> list:
    try:
        names = os.listdir(NOTIFICATIONS_DIR)
    except OSError:
        return []
    items = []
    for name in names:
        if not name.endswith(".json"):
            continue
        try:
            with open(os.path.join(NOTIFICATIONS_DIR, name)) as fh:
                payload = json.load(fh)
            if isinstance(payload, dict) and "id" in payload:
                items.append(payload)
        except (OSError, ValueError):
            continue
    items.sort(key=lambda item: (item.get("created_at", 0), item.get("id", "")))
    return items


def remove_notification(notification_id: str) -> bool:
    try:
        os.unlink(notification_path(notification_id))
        return True
    except OSError:
        return False


def log_event(kind: str, payload: dict, by: str = None) -> None:
    ensure_dirs()
    entry = {
        "ts": time.time(),
        "type": kind,
        "id": payload.get("id"),
        "title": payload.get("title"),
        "severity": payload.get("severity"),
        "by": by,
    }
    if payload.get("jump"):
        entry["jump_pane"] = payload["jump"].get("pane")
    # Small appended lines are atomic enough on POSIX; no replace dance here
    # (os.replace would clobber the existing log).
    try:
        with open(EVENTS_PATH, "a") as fh:
            fh.write(json.dumps(entry) + "\n")
    except OSError:
        pass


def read_events(limit: int = 50) -> list:
    try:
        with open(EVENTS_PATH) as fh:
            lines = fh.read().splitlines()
    except OSError:
        return []
    events = []
    for line in lines[-limit:]:
        try:
            events.append(json.loads(line))
        except ValueError:
            continue
    return events


def write_notification(
    title: str,
    body: str,
    severity: str,
    timeout_ms: int,
    jump: dict,
    action_label: str,
    notification_id: str,
    config: dict,
) -> dict:
    ensure_dirs()
    payload = {
        "id": sanitize_id(notification_id),
        "title": str(title or "Notification").strip()[:200],
        "body": str(body or "").strip()[:4000],
        "severity": severity if severity in SEVERITIES else "info",
        "timeout_ms": int(timeout_ms),
        "jump": jump,
        "action_label": action_label,
        "created_at": time.time(),
    }
    path = notification_path(payload["id"])
    tmp = path + ".%d.tmp" % os.getpid()
    with open(tmp, "w") as fh:
        json.dump(payload, fh)
    os.replace(tmp, path)
    _prune(config)
    log_event("shown", payload, by="agent")
    return payload


def _prune(config: dict) -> None:
    limit = max(1, int(config.get("max_notifications", 5)))
    items = read_notifications()
    for item in items[: max(0, len(items) - limit)]:
        remove_notification(item["id"])


def _pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    # A zombie (e.g. the finished tmux CLI, unreaped by a long-lived spawner
    # like the MCP server) must not count as a running popup.
    try:
        out = subprocess.run(
            ["ps", "-p", str(pid), "-o", "stat="],
            capture_output=True, text=True,
        ).stdout.strip()
    except OSError:
        return True
    return not out.startswith("Z")


def popup_info() -> dict:
    try:
        with open(POPUP_PATH) as fh:
            info = json.load(fh)
    except (OSError, ValueError):
        return None
    pid = info.get("pid")
    if not isinstance(pid, int) or not _pid_alive(pid):
        return None
    return info


def _wrapped_lines(text: str, width: int) -> list:
    lines = []
    for raw in str(text or "").split("\n"):
        wrapped = textwrap.wrap(raw, width) or [""]
        lines.extend(wrapped)
    return lines


def popup_geometry(items: list, client: dict, config: dict):
    """Compute popup -w/-h. Mirrors renderer.py's layout exactly."""
    max_width = min(int(config.get("max_width", 64)), max(30, client["width"] - 2))
    # 30 is the minimum that fits the button row "[↵ Jump]  [esc Dismiss]".
    width = 30
    height = 3  # borders + header line
    for item in items:
        title_lines = _wrapped_lines(item.get("title", ""), max_width - 4) or [""]
        body_lines = _wrapped_lines(item.get("body", ""), max_width - 4)
        for line in title_lines + body_lines:
            width = max(width, min(max_width, len(line) + 4))
        # badge + title + body + button row + blank separator
        height += 1 + len(title_lines) + len(body_lines) + 1 + 1
    height = max(7, min(height, client["height"] - 2))
    return width, height


def _border_style(items: list) -> str:
    worst = max(
        (SEVERITY_RANK.get(item.get("severity"), 0) for item in items), default=0
    )
    for severity, rank in SEVERITY_RANK.items():
        if rank == worst:
            return "fg=" + SEVERITY_COLOR[severity]
    return "fg=colour39"


def ensure_popup(client: dict, config: dict) -> dict:
    """Make sure a renderer popup is running for this client; spawn if needed."""
    running = popup_info()
    items = read_notifications()
    if not items:
        return running
    width, height = popup_geometry(items, client, config)
    if running:
        # A running popup keeps its spawn-time size; if the item set grew or
        # shrank, close it so it is redrawn at the right size (otherwise cards
        # that no longer fit are dropped and the popup looks empty).
        if running.get("width") == width and running.get("height") == height:
            return running
        tmux.run("display-popup", "-C", "-c", running.get("client") or client["tty"])
        deadline = time.time() + 1.0
        while popup_info() and time.time() < deadline:
            time.sleep(0.05)
    title = "%d notification%s" % (len(items), "" if len(items) == 1 else "s")
    cmd = [
        "tmux",
        "display-popup",
        "-c", client["tty"],
        "-x", "R",
        "-y", "P",
        "-w", str(width),
        "-h", str(height),
        "-b", str(config.get("border", "rounded")),
        "-T", title,
        "-S", _border_style(items),
        "-E", sys.executable, RENDERER,
        "--state", STATE_DIR,
        "--client", client["tty"],
    ]
    pane = tmux.active_pane(client["tty"])
    if pane:
        cmd[4:4] = ["-t", pane]
    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
    info = {
        "pid": proc.pid, "client": client["tty"], "started": time.time(),
        "width": width, "height": height,
    }
    tmp = POPUP_PATH + ".%d.tmp" % os.getpid()
    with open(tmp, "w") as fh:
        json.dump(info, fh)
    os.replace(tmp, POPUP_PATH)
    return info


def prune_stale() -> int:
    """Expire timed-out items when no renderer is running to expire them.

    Without this, a notification written when the popup could not spawn (or
    after the renderer died) would linger and flash on the next popup open.
    """
    if popup_info():
        return 0
    now = time.time()
    removed = 0
    for item in read_notifications():
        timeout = item.get("timeout_ms") or 0
        if timeout and now >= item.get("created_at", now) + timeout / 1000.0:
            if remove_notification(item["id"]):
                log_event("expired", item, by="stale-cleanup")
                removed += 1
    return removed


def notify(
    title: str,
    body: str = "",
    severity: str = "info",
    timeout_ms=None,
    sticky=None,
    action_label: str = None,
    tmux_pane: str = None,
    notification_id: str = None,
    config: dict = None,
) -> dict:
    """Show (or update) a notification popup. Returns a result dict."""
    config = config or load_config()
    ensure_dirs()
    prune_stale()
    if sticky is True:
        timeout = 0
    elif timeout_ms is not None:
        timeout = max(0, int(timeout_ms))
    elif sticky is False:
        timeout = int(config.get("default_timeout_ms", 8000))
    else:
        timeout = 0 if config.get("sticky_by_default") else int(config.get("default_timeout_ms", 8000))
    jump = None
    pane = tmux_pane or os.environ.get("TMUX_PANE")
    if pane:
        jump = tmux.resolve_pane(str(pane))
    notification_id = notification_id or "n%d-%s" % (time.time_ns(), os.getpid())
    payload = write_notification(
        title, body, severity, timeout, jump, action_label, notification_id, config
    )
    client = tmux.default_client(jump["session"] if jump else None)
    if client is None:
        return {
            "error": "no attached tmux client found; is this agent running inside tmux?",
            "id": payload["id"],
        }
    ensure_popup(client, config)
    return {
        "id": payload["id"],
        "client": client["tty"],
        "jump": bool(jump),
        "timeout_ms": timeout,
        "active_count": len(read_notifications()),
    }


def dismiss(notification_id: str = None) -> dict:
    ensure_dirs()
    removed = []
    for item in read_notifications():
        if notification_id is None or item["id"] == notification_id:
            if remove_notification(item["id"]):
                log_event("dismissed", item, by="agent")
                removed.append(item["id"])
    if notification_id is not None and not removed:
        return {"error": "unknown notification id: %s" % notification_id}
    return {"dismissed": len(removed), "ids": removed}


def status() -> dict:
    return {
        "notifications": read_notifications(),
        "events": read_events(30),
        "popup_running": bool(popup_info()),
    }
