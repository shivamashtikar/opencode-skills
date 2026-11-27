#!/usr/bin/env python3
"""Headless tests for tmux-mcp core + renderer.

Runs the renderer as a subprocess with piped stdin (non-tty mode), feeding
SGR mouse sequences and keys, and verifies state/events. The jump target is
resolved to the user's current view so tmux switch commands are no-ops.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PY = sys.executable
T = tempfile.mkdtemp(prefix="tmux-mcp-test-")
os.environ["XDG_STATE_HOME"] = os.path.join(T, "state")
os.environ["XDG_CONFIG_HOME"] = os.path.join(T, "config")

sys.path.insert(0, os.path.join(REPO, "tmux_mcp"))
import core  # noqa: E402

failures = []


def check(name, cond, extra=""):
    print(("PASS " if cond else "FAIL ") + name + ((" -- " + extra) if extra and not cond else ""))
    if not cond:
        failures.append(name)


def current_view():
    """The attached client's active pane, so jump tests are visual no-ops."""
    try:
        tty = subprocess.run(
            ["tmux", "list-clients", "-F", "#{client_tty}"],
            capture_output=True, text=True,
        ).stdout.splitlines()[0].strip()
        out = subprocess.run(
            ["tmux", "display-message", "-p", "-t", tty,
             "#{session_id}\t#{window_id}\t#{pane_id}"],
            capture_output=True, text=True,
        ).stdout.strip()
        session, window, pane = out.split("\t")
        return {"session": session, "window": window, "pane": pane}
    except Exception:
        return None


VIEW = current_view()


def payload(title, severity="info", timeout=60000, jump=None, nid="n"):
    return dict(
        title=title, body="body of %s\nsecond line" % title, severity=severity,
        timeout_ms=timeout, jump=jump, action_label=None, notification_id=nid,
    )


def reset_state(*payloads):
    shutil.rmtree(core.STATE_DIR, ignore_errors=True)
    for p in payloads:
        core.write_notification(**p, config=core.load_config())


def run_renderer(input_bytes, hold_open=0.0, extra=()):
    argv = [PY, os.path.join(REPO, "tmux_mcp", "renderer.py"),
            "--state", core.STATE_DIR, "--client", "/dev/null",
            "--width", "60", "--height", "20", "--debug", *extra]
    if hold_open:
        proc = subprocess.Popen(argv, stdin=subprocess.PIPE,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        time.sleep(hold_open)
        proc.stdin.close()
        proc.stdin = None  # closed; communicate() must not try to flush it
        out, err = proc.communicate(timeout=10)
        return proc.returncode, out, err
    proc = subprocess.run(argv, input=input_bytes, capture_output=True, timeout=15)
    return proc.returncode, proc.stdout, proc.stderr


def events_of(nid=None):
    return [e for e in core.read_events(200) if nid is None or e["id"] == nid]


# ---------------------------------------------------------------- core
cfg = core.load_config()
check("config defaults",
      cfg["default_timeout_ms"] == 8000 and cfg["auto"]["permission_asked"]["sticky"] is True)

os.makedirs(core.CONFIG_DIR, exist_ok=True)
with open(core.CONFIG_PATH, "w") as fh:
    json.dump({"default_timeout_ms": 1234, "auto": {"turn_done": {"enabled": False}}}, fh)
cfg = core.load_config()
check("config deep merge",
      cfg["default_timeout_ms"] == 1234 and cfg["auto"]["turn_done"]["enabled"] is False
      and cfg["auto"]["permission_asked"]["enabled"] is True)

check("sanitize id", core.sanitize_id("a/b c:d") == "a_b_c_d")

core.write_notification("T1", "b1", "info", 0, None, None, "n1", cfg)
core.write_notification("T2", "b2", "error", 0, None, None, "n2", cfg)
check("write+read+sort", [i["id"] for i in core.read_notifications()] == ["n1", "n2"])

core.write_notification("T1b", "b1", "info", 0, None, None, "n1", cfg)
items = core.read_notifications()
check("re-notify replaces", len(items) == 2 and items[-1]["title"] == "T1b",
      str([i["id"] for i in items]))

for i in range(6):
    core.write_notification("bulk", "", "info", 0, None, None, "bulk%d" % i, cfg)
items = core.read_notifications()
check("prune keeps newest",
      [i["id"] for i in items] == ["bulk1", "bulk2", "bulk3", "bulk4", "bulk5"],
      str([i["id"] for i in items]))

check("dismiss one", core.dismiss("bulk1").get("dismissed") == 1)
check("dismiss unknown errors", "error" in core.dismiss("nope"))
check("dismiss all", core.dismiss().get("dismissed") == 4)
check("events logged", {e["type"] for e in core.read_events(200)} >= {"shown", "dismissed"})

geo = core.popup_geometry([{"title": "hello world", "body": "x" * 10}],
                          {"width": 120, "height": 40}, cfg)
check("geometry sane", geo[0] >= 30 and geo[1] >= 7, str(geo))

# zombie liveness: an unreaped dead child must not count as "running"
zombie = subprocess.Popen(["sleep", "0"])
time.sleep(0.3)  # let it exit; never wait()ed -> stays a zombie of this process
check("zombie pid not alive", core._pid_alive(zombie.pid) is False)
check("own pid alive", core._pid_alive(os.getpid()) is True)
check("missing pid dead", core._pid_alive(999_999) is False)

# stale pruning: expired items with no live renderer are removed on notify
reset_state(payload("Old", nid="old1", timeout=100))
time.sleep(0.3)
with open(core.POPUP_PATH, "w") as fh:  # popup "running": this live process
    json.dump({"pid": os.getpid(), "client": "x", "started": time.time()}, fh)
check("prune skipped while popup runs", core.prune_stale() == 0)
os.unlink(core.POPUP_PATH)
check("prune removes stale orphans", core.prune_stale() == 1 and not core.read_notifications())
check("stale expiry logged", any(e["type"] == "expired" and e.get("by") == "stale-cleanup"
                                 for e in core.read_events(200)))

# ------------------------------------------------------------- renderer
STATE = core.STATE_DIR

reset_state(payload("Alpha", nid="a1", jump=VIEW))
rc, out, err = run_renderer(b"")
check("renderer exits 0 on EOF", rc == 0, err.decode()[:200])
check("renderer draws title", b"Alpha" in out)
check("mouse enabled then restored", b"\x1b[?1000h" in out and b"\x1b[?1000l" in out)
check("cursor hidden then restored", b"\x1b[?25l" in out and b"\x1b[?25h" in out)

debug = [json.loads(l) for l in err.decode().splitlines() if l.startswith("{")]
jump_btn = next((b for b in (debug[0]["buttons"] if debug else []) if b["action"] == "jump"), None)
check("jump button registered", jump_btn is not None,
      err.decode()[:300] if jump_btn is None else "")

if jump_btn and VIEW:
    seq = b"\x1b[<0;%d;%dM" % (jump_btn["x0"] + 1, jump_btn["row"] + 1)
    rc, out, err = run_renderer(seq)
    check("click Jump logs jumped", any(e["type"] == "jumped" for e in events_of("a1")))
    check("click Jump removes item", all(i["id"] != "a1" for i in core.read_notifications()))
else:
    check("click Jump logs jumped", False, "no jump button or no tmux view")

reset_state(payload("Beta", severity="warning", nid="b1"))
run_renderer(b"\x1b")
check("Esc dismisses", any(e["type"] == "dismissed" and e["by"] == "user" for e in events_of("b1")))

reset_state(payload("Gamma", nid="c1", timeout=400))
rc, out, err = run_renderer(b"", hold_open=1.2)
check("timeout expires", any(e["type"] == "expired" for e in events_of("c1")))
check("renderer exits 0 after expiry", rc == 0)

reset_state(payload("D1", nid="d1"), payload("D2", nid="d2"))
run_renderer(b"q")
check("q dismisses all", core.read_notifications() == [])

reset_state(payload("E1", nid="e1"), payload("E2", nid="e2", jump=VIEW))
run_renderer(b"j\r")
check("j then Enter jumps selection", any(e["type"] == "jumped" for e in events_of("e2")),
      json.dumps(events_of()))
check("unselected item untouched", [i["id"] for i in core.read_notifications()] == ["e1"])

reset_state(payload("F1", nid="f1"))
run_renderer(b"\x1b[<64;3;2M\x1b[<0;3;2m\x1b[A\x1bOA")
check("wheel/arrow/release ignored", any(e["type"] == "shown" for e in events_of("f1"))
      and all(e["type"] != "dismissed" for e in events_of("f1")))

# Regression: a card taller than the popup must still render (never header-only).
sys.path.insert(0, os.path.join(REPO, "tmux_mcp"))
import renderer as _r
tall = dict(id="t1", title="Approval needed", severity="question", created_at=0,
            jump={"session": "$0", "window": "@0", "pane": "%0"},
            body="\n".join("line %d" % i for i in range(10)))
lines, btns, cards = _r.build_frame([tall], 0, 60, 6)
check("tall card still renders in short popup", len(cards) == 1 and any("Approval" in l for l in lines),
      repr(lines))
check("buttons kept and inside frame", btns and all(b["row"] < 6 for b in btns), repr(btns))

print()
print("state dir (kept for inspection):", T)
print("FAILURES:", failures if failures else "none")
sys.exit(1 if failures else 0)
