#!/usr/bin/env python3
"""tmux-mcp CLI: show/dismiss tmux popup notifications.

Stdlib only, Python 3.9+.
"""
import argparse
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import core


def main():
    parser = argparse.ArgumentParser(
        prog="tmux-mcp", description="tmux popup notifications for agents"
    )
    sub = parser.add_subparsers(dest="command", required=True)

    n = sub.add_parser("notify", help="show a notification popup")
    n.add_argument("--title", required=True, help="short heading")
    n.add_argument("--body", default="", help="details; newlines allowed")
    n.add_argument("--severity", default="info", choices=list(core.SEVERITIES))
    n.add_argument("--timeout-ms", type=int, default=None, help="auto-remove after ms; 0 = sticky")
    n.add_argument("--sticky", action="store_true", help="stay until clicked")
    n.add_argument("--id", dest="notification_id", default=None, help="stable id; re-notify replaces")
    n.add_argument("--action-label", default=None, help="label for the jump button")
    n.add_argument("--tmux-pane", default=None, help="pane id like %%69 to jump to")

    d = sub.add_parser("dismiss", help="dismiss notifications (all when no id given)")
    d.add_argument("id", nargs="?", default=None)

    sub.add_parser("list", help="list active notifications and recent events")

    args = parser.parse_args()

    if args.command == "notify":
        result = core.notify(
            title=args.title,
            body=args.body,
            severity=args.severity,
            timeout_ms=args.timeout_ms,
            sticky=True if args.sticky else None,
            action_label=args.action_label,
            tmux_pane=args.tmux_pane,
            notification_id=args.notification_id,
        )
    elif args.command == "dismiss":
        result = core.dismiss(args.id)
    else:
        result = core.status()

    print(json.dumps(result, indent=2))
    return 1 if isinstance(result, dict) and "error" in result else 0


if __name__ == "__main__":
    sys.exit(main())
