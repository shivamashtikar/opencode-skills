#!/usr/bin/env bash
# Install the spoken-summary hook (plus the tts-relay.app launcher) into ~/.claude/hooks
# and the OpenCode plugin into ~/.config/opencode/plugins/agent-tts. Does NOT edit any
# settings file: register the hook yourself (see README.md). Safe to re-run.
#   ./install.sh [--copy|--link] [--no-build] [--dry-run]
set -euo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)"
DEST="$HOME/.claude/hooks"   # fixed: the scripts look for each other here
OCDEST="$HOME/.config/opencode/plugins/agent-tts"   # OpenCode plugin (server part)
MODE=copy
BUILD=1
DRY=0

for arg in "$@"; do
  case "$arg" in
    --copy) MODE=copy ;;
    --link) MODE=link ;;
    --no-build) BUILD=0 ;;
    --dry-run) DRY=1 ;;
    -h|--help) sed -n '2,4p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

FILES="speak-summary.sh tts-lib.sh tts tts-panel/main.swift tts-panel/build.sh tts-split/main.swift tts-split/build.sh"

# Put one file in place. A differing file already there is kept as <name>.bak.<timestamp>.
put() {
  local src="$1" dst="$2"
  if [ "$MODE" = link ] && [ -L "$dst" ] && [ "$(readlink "$dst")" = "$src" ]; then return 0; fi
  if [ "$MODE" = copy ] && [ ! -L "$dst" ] && [ -f "$dst" ] && cmp -s "$src" "$dst"; then return 0; fi
  if [ "$DRY" = 1 ]; then echo "would $MODE: $dst"; return 0; fi
  mkdir -p "$(dirname "$dst")"
  if [ -L "$dst" ]; then
    rm -f "$dst"   # remove the link itself, never write through it into the repo
  elif [ -e "$dst" ]; then
    if cmp -s "$src" "$dst"; then rm -f "$dst"; else mv "$dst" "$dst.bak.$(date +%s)"; fi
  fi
  if [ "$MODE" = link ]; then ln -s "$src" "$dst"; else cp -p "$src" "$dst"; fi
  echo "$MODE: $dst"
  prune_backups "$dst"
}

# Keep only the two newest backups of a file (the names end in a timestamp).
prune_backups() {
  local old
  { ls "$1".bak.* 2>/dev/null || true; } | sort -r | tail -n +3 | while IFS= read -r old; do
    rm -f "$old"
  done
}

for f in $FILES; do put "$SRC/$f" "$DEST/$f"; done
put "$SRC/opencode-plugin/index.js" "$OCDEST/index.js"
put "$SRC/tts-relay.app/Contents/MacOS/tts-relay" "$DEST/tts-relay.app/Contents/MacOS/tts-relay"
put "$SRC/tts-relay.app/Contents/Info.plist" "$DEST/tts-relay.app/Contents/Info.plist"

[ "$DRY" = 1 ] && exit 0

# Record what was installed, so `tts doctor` can spot files that have changed since.
( cd "$DEST" && shasum "$DEST/speak-summary.sh" "$DEST/tts-lib.sh" "$DEST/tts" \
    "$DEST/tts-panel/main.swift" "$DEST/tts-split/main.swift" \
    "$DEST/tts-relay.app/Contents/MacOS/tts-relay" > "$DEST/.agent-tts-manifest" )
[ -f "$OCDEST/index.js" ] && shasum "$OCDEST/index.js" >> "$DEST/.agent-tts-manifest"

if [ "$BUILD" = 1 ]; then
  if command -v swiftc >/dev/null 2>&1; then
    bash "$DEST/tts-split/build.sh"
    bash "$DEST/tts-panel/build.sh"
  else
    echo "swiftc not found: no popup or sentence tokenizer (speech still works)."
    echo "Install the command line tools with: xcode-select --install"
  fi
fi

for tool in say jq perl; do
  command -v "$tool" >/dev/null 2>&1 || echo "warning: '$tool' is missing; the hook will not work without it"
done

echo "done. Next: register the hook / plugin and add the marker rule (see $SRC/README.md)."
