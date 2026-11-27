#!/usr/bin/env python3
"""Popup renderer for tmux-mcp: draws active notifications inside a tmux popup.

Stdlib only, Python 3.9+. Launched by core.ensure_popup via:

    tmux display-popup ... -E <python> renderer.py --state DIR --client TTY

Reads notification JSON files from DIR/notifications, draws one card per
item, handles SGR mouse clicks and keys, jumps to the notification's pane on
request, and exits when nothing is left (which closes the popup).

Never blocks the user: Esc or q always dismisses.
"""
import argparse
import fcntl
import json
import os
import re
import select
import signal
import struct
import sys
import termios
import textwrap
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import core
import tmux

RESET = "\x1b[0m"
MOUSE_ON = "\x1b[?1000h\x1b[?1006h"
MOUSE_OFF = "\x1b[?1006l\x1b[?1000l"
CURSOR_OFF = "\x1b[?25l"
CURSOR_ON = "\x1b[?25h"
CLEAR = "\x1b[H\x1b[2J"

MOUSE_RE = re.compile(rb"\x1b\[<(\d+);(\d+);(\d+)([Mm])")
CSI_RE = re.compile(rb"\x1b\[[0-9:;<=>?]*[ -/]*[@-~]|\x1bO[A-Za-z]")
# An incomplete escape sequence that arrived split across reads; hold back.
PARTIAL_CSI_RE = re.compile(rb"\x1b\[[0-9:;<=>?]*[ -/]*$")

COLORS = {
    "error": ("196", "✖"),
    "question": ("201", "?"),
    "warning": ("214", "⚠"),
    "success": ("46", "✔"),
    "info": ("39", "i"),
}


def fg(code, text, bold=False):
    return "\x1b[%d;38;5;%sm%s%s" % (1 if bold else 0, code, text, RESET)


def dim(text):
    return "\x1b[2m%s%s" % (text, RESET)


def term_size():
    try:
        packed = fcntl.ioctl(1, termios.TIOCGWINSZ, b"\x00" * 8)
        rows, cols = struct.unpack("HHHH", packed)[:2]
        if cols and rows:
            return cols, rows
    except OSError:
        pass
    return 60, 12


def header_text(count, width):
    if width >= 62:
        return " %d active · j/k select · Enter jump · Esc dismiss · q all" % count
    if width >= 42:
        return " %d active · j/k · ↵ jump · esc" % count
    return " %d active" % count


def build_card(item, idx, selected, width):
    code, icon = COLORS.get(item.get("severity"), COLORS["info"])
    wrap_at = max(10, width - 4)
    lines = []
    buttons = []

    marker = fg(code, "▎", bold=True) if selected else " "
    digit = dim(str(idx + 1)) if idx < 9 else " "
    badge = fg(code, "%s %s" % (icon, str(item.get("severity", "info")).upper()), bold=True)
    stamp = dim("· " + time.strftime("%H:%M", time.localtime(item.get("created_at", time.time()))))
    lines.append("%s %s %s %s" % (marker, digit, badge, stamp))

    for line in textwrap.wrap(item.get("title") or "", wrap_at) or [""]:
        lines.append("  " + fg(code, line, bold=True) if line else "")
    for raw in str(item.get("body") or "").split("\n"):
        for line in textwrap.wrap(raw, wrap_at):
            lines.append("  " + dim(line))

    row_in_block = len(lines)
    label = str(item.get("action_label") or "Jump")[: max(6, width - 20)]
    col = 2
    line = "  "
    if item.get("jump"):
        seg = "[↵ %s]" % label
        buttons.append(
            {"x0": col, "x1": col + len(seg) - 1, "row_in_block": row_in_block,
             "action": "jump", "idx": idx}
        )
        line += fg("81", seg)
        col += len(seg) + 2
        line += "  "
    seg = "[esc Dismiss]"
    buttons.append(
        {"x0": col, "x1": col + len(seg) - 1, "row_in_block": row_in_block,
         "action": "dismiss", "idx": idx}
    )
    line += fg("245", seg)
    lines.append(line)
    lines.append("")
    return lines, buttons


def build_frame(items, selection, width, height):
    lines = [dim(header_text(len(items), width))]
    buttons = []
    cards = []
    avail = height - 1
    for idx, item in enumerate(items):
        block, block_buttons = build_card(item, idx, idx == selection, width)
        if len(block) > avail:
            if not cards and avail >= 3:
                # Never show an empty popup: squeeze the first card in by
                # trimming body lines, keeping badge, title and the button row.
                block = block[: avail - 2] + block[-2:]
                for button in block_buttons:
                    button["row_in_block"] = len(block) - 2
            else:
                if avail > 0:
                    lines.append(dim(" +%d more" % (len(items) - idx)))
                break
        row0 = len(lines)
        lines.extend(block)
        cards.append({"row0": row0, "row1": len(lines) - 1, "idx": idx})
        for button in block_buttons:
            button["row"] = row0 + button["row_in_block"]
            buttons.append(button)
        avail -= len(block)
    return lines[:height], buttons, cards


def draw(items, selection, width, height, debug=False):
    lines, buttons, cards = build_frame(items, selection, width, height)
    sys.stdout.write(CLEAR + "\r\n".join(lines))
    sys.stdout.flush()
    if debug:
        sys.stderr.write(
            json.dumps({"width": width, "height": height,
                        "buttons": buttons, "cards": cards}) + "\n"
        )
        sys.stderr.flush()
    return buttons, cards


def expire_items():
    items = core.read_notifications()
    now = time.time()
    changed = False
    for item in items:
        timeout = item.get("timeout_ms") or 0
        if timeout and now >= item.get("created_at", now) + timeout / 1000.0:
            if core.remove_notification(item["id"]):
                core.log_event("expired", item, by="timer")
                changed = True
    if changed:
        return core.read_notifications()
    return items


def dispatch(action, idx, client):
    items = core.read_notifications()
    if idx is not None and idx >= len(items):
        return
    if action == "jump":
        item = items[idx]
        if item.get("jump"):
            tmux.switch_to(client, item["jump"])
            core.log_event("jumped", item, by="user")
        else:
            core.log_event("dismissed", item, by="user")
        core.remove_notification(item["id"])
    elif action == "dismiss":
        item = items[idx]
        if core.remove_notification(item["id"]):
            core.log_event("dismissed", item, by="user")
    elif action == "dismiss_all":
        for item in items:
            if core.remove_notification(item["id"]):
                core.log_event("dismissed", item, by="user")


def apply_action(action, items, selection, buttons, cards, client):
    if action[0] == "click":
        _, col, row = action
        for button in buttons:
            if button["row"] == row and button["x0"] <= col <= button["x1"]:
                dispatch(button["action"], button["idx"], client)
                return selection
        for card in cards:
            if card["row0"] <= row <= card["row1"]:
                return card["idx"]
        return selection
    key = action[1]
    if key == "enter":
        dispatch("jump", selection, client)
    elif key.isdigit() and key != "0":
        if int(key) <= len(items):
            dispatch("jump", int(key) - 1, client)
    elif key in ("j", "tab"):
        selection = (selection + 1) % len(items)
    elif key == "k":
        selection = (selection - 1) % len(items)
    elif key in ("esc", "d", "x"):
        dispatch("dismiss", selection, client)
    elif key == "q":
        dispatch("dismiss_all", None, client)
    return selection


def parse_input(buf):
    actions = []
    rest = buf
    while rest:
        m = MOUSE_RE.match(rest)
        if m:
            # Button 0 press only; releases and drags are consumed silently.
            if m.group(4) == b"M" and int(m.group(1)) == 0:
                actions.append(("click", int(m.group(2)) - 1, int(m.group(3)) - 1))
            rest = rest[m.end():]
            continue
        m = CSI_RE.match(rest)
        if m:
            rest = rest[m.end():]
            continue
        if len(rest) > 1 and PARTIAL_CSI_RE.match(rest):
            # Split escape sequence; wait for the rest of it.
            return actions, rest
        b = rest[:1]
        if b == b"\x1b":
            actions.append(("key", "esc"))
            rest = rest[1:]
        elif b in (b"\r", b"\n"):
            actions.append(("key", "enter"))
            rest = rest[1:]
        elif b == b"\t":
            actions.append(("key", "tab"))
            rest = rest[1:]
        elif b in (b"\x7f", b"\x03", b"\x04"):
            rest = rest[1:]
        else:
            try:
                ch = rest[:1].decode("ascii")
            except UnicodeDecodeError:
                ch = ""
            if ch:
                actions.append(("key", ch.lower()))
            rest = rest[1:]
    return actions, b""


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--state", required=True)
    parser.add_argument("--client", required=True)
    parser.add_argument("--width", type=int, default=None)
    parser.add_argument("--height", type=int, default=None)
    parser.add_argument("--debug", action="store_true")
    args = parser.parse_args()

    # The popup process inherits the tmux server's environment, not the
    # spawner's, so trust the explicit --state path over the environment.
    core.NOTIFICATIONS_DIR = os.path.join(args.state, "notifications")
    core.EVENTS_PATH = os.path.join(args.state, "events.jsonl")

    width, height = term_size()
    if args.width:
        width = args.width
    if args.height:
        height = args.height

    saved = None
    if sys.stdin.isatty():
        saved = termios.tcgetattr(0)
        raw = termios.tcgetattr(0)
        raw[3] &= ~(termios.ECHO | termios.ICANON | termios.ISIG)
        termios.tcsetattr(0, termios.TCSANOW, raw)

    sys.stdout.write(MOUSE_ON + CURSOR_OFF)
    sys.stdout.flush()

    selection = 0
    buf = b""
    last_sig = None
    buttons = []
    cards = []
    try:
        while True:
            items = expire_items()
            if not items:
                break
            if selection >= len(items):
                selection = len(items) - 1
            sig = ([(item["id"], item.get("created_at")) for item in items], selection)
            if sig != last_sig:
                buttons, cards = draw(items, selection, width, height, args.debug)
                last_sig = sig
            ready, _, _ = select.select([0], [], [], 0.2)
            if not ready:
                continue
            chunk = os.read(0, 4096)
            if not chunk:
                break
            buf += chunk
            actions, buf = parse_input(buf)
            for action in actions:
                selection = apply_action(action, items, selection, buttons, cards, args.client)
    finally:
        sys.stdout.write(MOUSE_OFF + CURSOR_ON + CLEAR)
        sys.stdout.flush()
        if saved is not None:
            termios.tcsetattr(0, termios.TCSANOW, saved)
    return 0


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    signal.signal(signal.SIGINT, lambda *_: sys.exit(0))
    sys.exit(main())
