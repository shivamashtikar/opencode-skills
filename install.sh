#!/usr/bin/env bash
# Install this repo's skills, prompts and commands into the OpenCode config dir.
#
#   ./install.sh [--copy|--link] [--dest DIR] [--only LIST] [--dry-run]
#
#   --copy      copy files (default): the config stays self-contained
#   --link      symlink to this checkout: edits here take effect immediately
#   --dest DIR  target config dir (default: $OPENCODE_CONFIG_DIR or ~/.config/opencode)
#   --only LIST comma-separated subset of: skills,prompts,commands
#   --dry-run   print what would happen, change nothing
#
# Only skills/, prompts/ and commands/ are read. Items are installed one by one,
# so anything else already in the destination is left alone. Re-running is safe.
set -euo pipefail

REPO="$(cd "$(dirname "$0")" && pwd)"
DEST="${OPENCODE_CONFIG_DIR:-$HOME/.config/opencode}"
MODE=copy
ONLY="skills,prompts,commands"
DRY=0

usage() { sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
  case "$1" in
    --copy) MODE=copy ;;
    --link) MODE=link ;;
    --dest) [ $# -ge 2 ] || { echo "--dest needs a value" >&2; exit 2; }; DEST="$2"; shift ;;
    --only) [ $# -ge 2 ] || { echo "--only needs a value" >&2; exit 2; }; ONLY="$2"; shift ;;
    --dry-run) DRY=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

for kind in $(echo "$ONLY" | tr ',' ' '); do
  case "$kind" in skills|prompts|commands) ;; *) echo "unknown --only entry: $kind" >&2; exit 2 ;; esac
done

run() { if [ "$DRY" = 1 ]; then echo "  [dry-run] $*"; else "$@"; fi; }

# Same content? (file or directory tree)
same() { diff -rq -x .DS_Store -x node_modules -x __pycache__ "$1" "$2" >/dev/null 2>&1; }

# Clear whatever is at $1 so the new item can take its place.
# A symlink is removed as a link (never written through into the repo); a real item
# that differs from the source $2 is kept as <name>.bak.<epoch>.
clear_target() {
  local t="$1" src="$2"
  if [ -L "$t" ]; then
    run rm -f "$t"
  elif [ -e "$t" ]; then
    if [ "$MODE" = link ] && ! same "$src" "$t"; then
      run mv "$t" "$t.bak.$(date +%s)"
      echo "  kept previous version as $(basename "$t").bak.*"
    else
      run rm -rf "$t"
    fi
  fi
}

install_item() {  # <kind> <source path>
  local kind="$1" src="$2" name t
  name="$(basename "$src")"
  t="$DEST/$kind/$name"
  clear_target "$t" "$src"
  if [ "$MODE" = link ]; then
    run ln -s "$src" "$t"
  elif [ -d "$src" ]; then
    run rsync -a --exclude node_modules --exclude __pycache__ --exclude .DS_Store "$src/" "$t/"
  else
    run cp "$src" "$t"
  fi
  if [ "$DRY" = 1 ]; then echo "would $MODE $kind/$name"; else echo "$MODE $kind/$name"; fi
  if [ "$MODE" = copy ] && [ -f "$src/web/package.json" ]; then
    echo "  note: $name has a web/ build; it runs 'npm ci' on first use (or install with --link)"
  fi
}

echo "mode=$MODE dest=$DEST"
[ "$DRY" = 1 ] && echo "(dry run: nothing will be changed)"

for kind in $(echo "$ONLY" | tr ',' ' '); do
  [ -d "$REPO/$kind" ] || continue
  run mkdir -p "$DEST/$kind"
  for src in "$REPO/$kind"/*; do
    case "$kind" in
      skills)  [ -d "$src" ] && [ -f "$src/SKILL.md" ] || continue ;;
      *)       [ -f "$src" ] || continue ;;
    esac
    install_item "$kind" "$src"
  done
done

echo "done."
