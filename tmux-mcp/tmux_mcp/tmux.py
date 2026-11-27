"""tmux command helpers for tmux-mcp.

Stdlib only, Python 3.9+.
"""

import subprocess
from typing import List, Optional, Tuple


def run(*args: str) -> Tuple[int, str, str]:
    proc = subprocess.run(["tmux", *args], capture_output=True, text=True)
    return proc.returncode, proc.stdout.strip(), proc.stderr.strip()


def clients() -> List[dict]:
    rc, out, _ = run(
        "list-clients", "-F", "#{client_tty}\t#{session_id}\t#{client_width}\t#{client_height}"
    )
    if rc != 0:
        return []
    result = []
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) != 4:
            continue
        try:
            result.append(
                {
                    "tty": parts[0],
                    "session_id": parts[1],
                    "width": int(parts[2]),
                    "height": int(parts[3]),
                }
            )
        except ValueError:
            continue
    return result


def default_client(preferred_session: Optional[str] = None) -> Optional[dict]:
    """The client attached to preferred_session, else the first attached client."""
    attached = clients()
    if not attached:
        return None
    if preferred_session:
        for client in attached:
            if client["session_id"] == preferred_session:
                return client
    return attached[0]


def active_pane(tty: str) -> Optional[str]:
    """Pane id of the window the client is currently viewing."""
    rc, out, _ = run("display-message", "-p", "-t", tty, "#{pane_id}")
    if rc == 0 and out.startswith("%"):
        return out
    return None


def resolve_pane(pane_id: str) -> Optional[dict]:
    """Map a pane id like %69 to {session, window, pane} tmux targets."""
    rc, out, _ = run(
        "display-message", "-p", "-t", pane_id, "#{session_id}\t#{window_id}\t#{pane_id}"
    )
    parts = out.split("\t")
    if rc != 0 or len(parts) != 3:
        return None
    return {"session": parts[0], "window": parts[1], "pane": parts[2]}


def switch_to(client_tty: str, jump: dict) -> None:
    """Focus the client on the notification's pane."""
    run("switch-client", "-c", client_tty, "-t", jump["session"])
    run("select-window", "-t", jump["window"])
    run("select-pane", "-t", jump["pane"])
