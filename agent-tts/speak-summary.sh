#!/usr/bin/env bash
# Claude Code Stop hook: speak the "🔊 Spoken:" paragraph at the end of Claude's reply.
# No marker in the reply -> silent. The rule that makes Claude write the marker lives in
# ~/.claude/CLAUDE.md.
#
# Also the Sarvam Code target: register this as a Stop hook in $SARVAM_HOME/config.toml
# (default ~/.sarvam/config.toml). Sarvam Code's Stop payload carries session_id, cwd,
# transcript_path, last_assistant_message and a turn_id extension. If the CLI runs in
# launchd's Background domain, the hook relays through tts-relay.app (see below).
#
# Also the OpenCode target: the plugin at ~/.config/opencode/plugins/agent-tts watches
# session.execution.succeeded, writes the payload ("app":"opencode") to a temp file and
# hands it to ~/.claude/hooks/tts-relay.app, which pipes it here from the GUI login
# session — the OpenCode server runs in launchd's Background domain, where `say`
# silently no-ops, so its plugins cannot speak directly.
#
# Parallel sessions take turns (one voice at a time, first come first served). A newer reply
# from the SAME session replaces that session's older one, whether it is speaking or waiting.
# The summary is prefixed with the project folder name ("In billing.") so you know who is talking.
#
# Controls:
#   mute:      touch ~/.claude/tts-off        unmute: rm ~/.claude/tts-off
#   stop now:  pkill -x say   (the next queued summary then starts)
# Optional env: SAY_VOICE (e.g. Rishi), SAY_RATE (words per minute),
#               TTS_MAX_CHARS (default 1500), TTS_PREFIX=0 (no project prefix)
#   OpenCode sends these as payload fields instead (say_voice, say_rate, tts_max_chars,
#   tts_prefix) because the relayed process does not inherit the server's environment;
#   an environment value set at speak time still wins.
#
# Visible state (read by the floating panel ~/.claude/hooks/tts-panel and by ~/.claude/hooks/tts):
#   ~/.claude/tts-state/current.json        who is speaking now + the player's pid
#   ~/.claude/tts-state/queue/<ms>-<session>.json   one file per waiting summary; the file name
#     sorts oldest first, and a worker only takes the lock when its file is the oldest live one.
set -u

STATE="$HOME/.claude/tts-state"
QDIR="$STATE/queue"
CUR="$STATE/current.json"
PANEL="$HOME/.claude/hooks/tts-panel/tts-panel"

now_ms() { perl -MTime::HiRes=time -e 'printf "%d", time*1000'; }

# Start the floating panel if it is not already running (it quits itself when idle).
launch_panel() {
  if [ -x "$PANEL" ] && ! pgrep -x tts-panel >/dev/null 2>&1; then
    nohup "$PANEL" </dev/null >/dev/null 2>&1 &
    disown 2>/dev/null
  fi
  return 0
}

SPLIT="$HOME/.claude/hooks/tts-split/tts-split"

# Split text into short speakable chunks (one `say` each), newline separated on stdout.
# Long single `say` calls sometimes stall or read garbage, so we speak sentence by sentence.
#   1. strip `[[` `]]` (say treats [[slnc 5000]]-style text as embedded commands), squash whitespace
#   2. sentences: Apple's tokenizer via tts-split; if it is missing/fails, a simple perl fallback
#   3. over-long sentences are cut at , ; : dashes, then at a word boundary (never mid-word)
#   4. neighbouring pieces are packed up to TTS_CHUNK_CHARS (default 180)
make_chunks() {
  local clean sents fb=0
  clean="$(printf '%s' "$1" | perl -CSD -pe 's/\[\[|\]\]//g; s/\s+/ /g; s/^ | $//g')"
  [ -n "$clean" ] || return 0
  sents=""
  [ -x "$SPLIT" ] && sents="$(printf '%s' "$clean" | "$SPLIT" 2>/dev/null)"
  if [ -z "$sents" ]; then sents="$clean"; fb=1; fi
  MAX="${TTS_CHUNK_CHARS:-180}" FB="$fb" SENTS="$sents" perl -CSD /dev/stdin <<'PERL'
use strict; use warnings;
my $MAX = $ENV{MAX}; my $HARD = int($MAX * 1.25);
my $in = $ENV{SENTS}; utf8::decode($in);
my @s;
if ($ENV{FB}) {   # fallback sentence splitter
  my $buf = '';
  for my $tok (split / (?=\S)/, $in) {
    $buf = length $buf ? "$buf $tok" : $tok;
    if ($tok =~ /[.!?\x{2026}\x{964}]["')\]]*$/ && $tok !~ /^(?:e\.g|i\.e|vs|etc|Dr|Mr|Mrs|Ms|No|Rs|approx|Fig|St)\.$/i) { push @s, $buf; $buf = '' }
  }
  push @s, $buf if length $buf;
} else { @s = grep { length } split /\n/, $in; }
my @p;
for my $s (@s) {
  if (length $s <= $HARD) { push @p, $s; next }
  my @cl = split /(?<=[,;:\x{2014}\x{2013}]) /, $s; my $c = '';
  for my $x (@cl) {
    if (length($c) + length($x) + 1 > $MAX && length $c) { push @p, $c; $c = $x } else { $c = length $c ? "$c $x" : $x }
  }
  push @p, $c if length $c;
}
my @q;
for my $x (@p) {
  while (length $x > $HARD) {
    my $i = rindex($x, ' ', $MAX); $i = index($x, ' ', $MAX) if $i < 40; last if $i < 0;
    push @q, substr($x, 0, $i); $x = substr($x, $i + 1);
  }
  push @q, $x;
}
my (@out, $cur); $cur = '';
for my $x (@q) {
  if (length $cur && length($cur) + 1 + length($x) > $MAX) { push @out, $cur; $cur = $x } else { $cur = length $cur ? "$cur $x" : $x }
}
push @out, $cur if length $cur;
binmode STDOUT, ':utf8'; print "$_\n" for @out;
PERL
}

# --- Worker mode: started detached by the hook below; waits for its turn, then speaks. ---
if [ "${TTS_WORKER:-}" = "1" ]; then
  mkdir -p "$QDIR"
  held=0
  cleanup() {
    if [ "$held" = 1 ]; then   # state file before lock, so a successor's file is never deleted
      rm -f "$CUR" "$STATE/paused" "$STATE/skip.$$"
      rm -f "$W_LOCK"
    fi
    if [ -f "$W_QFILE" ] && [ "$(jq -r '.workerPid // empty' "$W_QFILE" 2>/dev/null)" = "$$" ]; then
      rm -f "$W_QFILE"   # only our own entry, never a newer reply's
    fi
  }
  trap cleanup EXIT

  # Join the queue (the file name carries the arrival time, so plain sorting is FIFO).
  jq -n --arg title "$W_TITLE" --arg project "$W_PROJECT" --arg excerpt "$W_EXCERPT" \
        --arg session "$W_SESSION" --arg link "${W_LINK:-}" --argjson enq "$W_ENQ" --argjson pid "$$" \
    '{title:$title,project:$project,excerpt:$excerpt,session:$session,link:$link,enqueuedAt:$enq,workerPid:$pid}' \
    > "$W_QFILE.tmp.$$" && mv "$W_QFILE.tmp.$$" "$W_QFILE"

  # Are we the oldest live entry? Also drops entries of dead workers and ones waiting > 10 min.
  is_head() {
    local now f pid enq; now="$(now_ms)"
    for f in "$QDIR"/*.json; do
      [ -e "$f" ] || continue
      pid="$(jq -r '.workerPid // 0' "$f" 2>/dev/null)"
      enq="$(jq -r '.enqueuedAt // 0' "$f" 2>/dev/null)"
      if ! kill -0 "$pid" 2>/dev/null || [ $((now - enq)) -gt 600000 ]; then rm -f "$f"; continue; fi
      [ "$f" = "$W_QFILE" ]
      return
    done
    return 1
  }

  # Wait for our turn. The lock is a file created with noclobber (O_EXCL) holding our pid.
  until is_head && ( set -C; echo "$$" > "$W_LOCK" ) 2>/dev/null; do
    # Superseded by a newer reply from this session while waiting: drop out.
    [ "$(cat "$W_GEN" 2>/dev/null)" = "$W_TOKEN" ] || exit 0
    # Skipped or cleared from the panel / `tts skip|clear` (our entry is gone), or muted: drop out.
    [ -f "$W_QFILE" ] || exit 0
    [ -e "$HOME/.claude/tts-off" ] && exit 0
    holder="$(cat "$W_LOCK" 2>/dev/null)"
    if [ -n "$holder" ]; then
      # Owner died without cleaning up (crash, kill -9): take the lock over.
      kill -0 "$holder" 2>/dev/null || rm -f "$W_LOCK"
    elif [ -n "$(find "$W_LOCK" -maxdepth 0 -mmin +5 2>/dev/null)" ]; then
      rm -f "$W_LOCK"   # empty and stale
    fi
    sleep 0.5
  done
  held=1
  [ "$(cat "$W_GEN" 2>/dev/null)" = "$W_TOKEN" ] || exit 0
  rm -f "$W_QFILE"   # we are speaking now, no longer waiting
  rm -f "$STATE/paused" "$STATE/skip.$$"
  launch_panel

  args=(-f -)
  [ -n "${W_VOICE:-}" ] && args+=(-v "$W_VOICE")
  [ -n "${W_RATE:-}" ] && args+=(-r "$W_RATE")

  # Stop between chunks if: a newer reply from this session replaced us, Stop was pressed
  # (`tts next` drops skip.<our pid>), or speech was muted.
  stop_requested() {
    [ "$(cat "$W_GEN" 2>/dev/null)" != "$W_TOKEN" ] \
      || [ -e "$STATE/skip.$$" ] || [ -e "$HOME/.claude/tts-off" ]
  }

  started="$(now_ms)"
  total="$(printf '%s\n' "$W_TEXT" | grep -c .)"
  i=0
  while IFS= read -r chunk; do
    [ -n "$chunk" ] || continue
    i=$((i + 1))
    stop_requested && break
    # Paused in the gap between chunks: hold here until resumed (or stopped).
    while [ -e "$STATE/paused" ]; do
      stop_requested && break 2
      sleep 0.3
    done
    say "${args[@]}" <<<"$chunk" &
    player=$!
    echo "$player" > "$W_SAY"
    jq -n --arg title "$W_TITLE" --arg project "$W_PROJECT" --arg excerpt "$chunk" \
          --arg session "$W_SESSION" --arg link "${W_LINK:-}" --argjson pid "$player" --argjson wpid "$$" \
          --argjson started "$started" --argjson chunk "$i" --argjson chunks "$total" \
      '{title:$title,project:$project,excerpt:$excerpt,session:$session,link:$link,pid:$pid,workerPid:$wpid,player:"say",startedAt:$started,chunk:$chunk,chunks:$chunks}' \
      > "$CUR.tmp.$$" && mv "$CUR.tmp.$$" "$CUR"
    wait "$player"
  done <<<"$W_TEXT"
  exit 0
fi

[ -e "$HOME/.claude/tts-off" ] && exit 0
command -v say >/dev/null 2>&1 || exit 0
command -v jq >/dev/null 2>&1 || exit 0

MAX_CHARS="${TTS_MAX_CHARS:-1500}"

input="$(cat)"

# If the agent runs in launchd's Background domain (for example Sarvam Code launched by a
# service or the desktop app), every child inherits that domain and `say` silently no-ops.
# Hand the payload to tts-relay.app, which LaunchServices runs in the Aqua login session.
# The relay sets TTS_RELAYED=1 so the relayed hook proceeds; a terminal (Aqua) hook skips this.
if [ "${TTS_RELAYED:-}" != "1" ] && [ "$(launchctl managername 2>/dev/null)" != "Aqua" ] \
  && command -v open >/dev/null 2>&1 && [ -d "$HOME/.claude/hooks/tts-relay.app" ]; then
  tmpdir="${TMPDIR:-/tmp}"; tmpdir="${tmpdir%/}"
  payload="$tmpdir/agent-tts-relay-$$-$(date +%s).json"
  printf '%s' "$input" > "$payload"
  open -n "$HOME/.claude/hooks/tts-relay.app" --args "$payload" >/dev/null 2>&1
  exit 0
fi

# Which agent app sent this? OpenCode: explicit "app":"opencode" (payload built by the OpenCode
# plugin, which also passes the session title in `.title`). Claude Code: snake_case + session_id.
# Grok Build: camelCase (sessionId, lastAssistantMessage). Cursor: conversation_id; its `stop`
# has no message text (only transcript_path, null in the newer Agent Host runtime), its
# `afterAgentResponse` has `text`.
agent="Claude"
if [ "$(printf '%s' "$input" | jq -r '.app // empty')" = "opencode" ]; then agent="OpenCode"
elif [ -n "$(printf '%s' "$input" | jq -r '.conversation_id // empty')" ]; then agent="Cursor"
elif [ -z "$(printf '%s' "$input" | jq -r '.session_id // empty')" ] \
  && [ -n "$(printf '%s' "$input" | jq -r '.sessionId // empty')" ]; then agent="Grok"
# Sarvam Code adds turn_id to the Stop payload (its extension to the Claude shape).
elif [ -n "$(printf '%s' "$input" | jq -r '.turn_id // empty')" ]; then agent="Sarvam Code"; fi

event="$(printf '%s' "$input" | jq -r '.hook_event_name // empty')"

# Per-call tuning from the payload: the OpenCode relay runs in the GUI login session and
# cannot inherit the sending process's environment, so voice/rate/limits ride in the JSON.
# Empty fields keep the environment defaults; the environment still wins when set.
[ -z "${SAY_VOICE:-}" ] && SAY_VOICE="$(printf '%s' "$input" | jq -r '.say_voice // empty')"
[ -z "${SAY_RATE:-}" ] && SAY_RATE="$(printf '%s' "$input" | jq -r '.say_rate // empty')"
[ -z "${TTS_PREFIX:-}" ] && TTS_PREFIX="$(printf '%s' "$input" | jq -r '.tts_prefix // empty')"
tmc="$(printf '%s' "$input" | jq -r '.tts_max_chars // empty')"
[ -z "${TTS_MAX_CHARS:-}" ] && [ -n "$tmc" ] && MAX_CHARS="$tmc"

# Opt-in payload capture for debugging a new app: touch ~/.claude/tts-debug
suffix=""
[ "$event" = "afterAgentResponse" ] && suffix="-response"
[ -e "$HOME/.claude/tts-debug" ] && { mkdir -p "$STATE"; printf '%s\n' "$input" > "$STATE/last-input.$agent$suffix.json"; }

[ "$(printf '%s' "$input" | jq -r '(.stop_hook_active // .stopHookActive) // false')" = "true" ] && exit 0
# Cursor reports how the turn ended; only speak completed ones.
[ "$agent" = "Cursor" ] && [ "$(printf '%s' "$input" | jq -r '.status // "completed"')" != "completed" ] && exit 0
session="$(printf '%s' "$input" | jq -r '(.session_id // .sessionId // .conversation_id) // "default"' | tr -cd 'A-Za-z0-9_-')"
cwd="$(printf '%s' "$input" | jq -r '(.cwd // .workspaceRoot // .workspace_roots[0]?) // empty')"
raw="$(printf '%s' "$input" | jq -r '(.last_assistant_message // .lastAssistantMessage) // empty')"
# Cursor can call us twice for one reply (afterAgentResponse, then stop). The first call that
# speaks records the generation id, and stop skips a generation that was already spoken.
generation="$(printf '%s' "$input" | jq -r '.generation_id // empty')"
spokenfile="$STATE/cursor-$session.spoken"
if [ "$event" = "afterAgentResponse" ]; then
  raw="$(printf '%s' "$input" | jq -r '.text // empty')"
elif [ "$agent" = "Cursor" ] && [ -n "$generation" ] && [ "$(cat "$spokenfile" 2>/dev/null)" = "$generation" ]; then
  exit 0
fi
transcript="$(printf '%s' "$input" | jq -r '.transcript_path // .transcriptPath // empty')"
if [ -z "$raw" ] && [ -n "$transcript" ] && [ -f "$transcript" ]; then
  # Cursor-style jsonl: {role, message:{content:[{type:text,text}]}}; take the assistant text
  # written since the last user message.
  raw="$(jq -rs '[.[] | select(.role != null)] as $m
    | (($m | to_entries | map(select(.value.role == "user")) | last | .key) // -1) as $i
    | $m[$i+1:] | map(select(.role == "assistant") | .message.content
        | if type == "array" then map(select(.type == "text") | .text) | join("") else (. // "") end)
    | join("\n")' "$transcript" 2>/dev/null)"
fi
[ -n "$raw" ] || exit 0

# Take everything after the LAST marker: 🔊 optionally followed by **Spoken:** / Spoken:
spoken="$(printf '%s' "$raw" | perl -CSD -0777 -ne '
  if (/.*\x{1F50A}\s*\**\s*Spoken\s*:?\s*\**\s*:?\s*(.*)\z/s) {
    my $t = $1;
    $t =~ s/```.*?```//gs;
    $t =~ s/\[([^\]]+)\]\([^)]*\)/$1/g;
    $t =~ s{https?://\S+}{link}g;
    $t =~ s/[`*_#>]//g;
    $t =~ s/[\x{1F000}-\x{1FFFF}\x{2190}-\x{21FF}\x{2600}-\x{27BF}\x{FE0F}]//g;
    $t =~ s/\s+/ /g;
    $t =~ s/^\s+|\s+$//g;
    print $t;
  }
')"
[ -n "$spoken" ] || exit 0
[ "$event" = "afterAgentResponse" ] && { mkdir -p "$STATE"; printf '%s' "$generation" > "$spokenfile"; }

if [ "${#spoken}" -gt "$MAX_CHARS" ]; then
  spoken="${spoken:0:$MAX_CHARS}"
  trimmed="$(printf '%s' "$spoken" | perl -0777 -pe 's/^(.*[.!?])\s.*$/$1/s')"
  [ -n "$trimmed" ] && spoken="$trimmed"
fi

# What the panel shows as the excerpt (before the project prefix is added).
excerpt="${spoken:0:240}"

# Say which project is talking, e.g. "In billing."
project=""
[ -n "$cwd" ] && project="$(basename "$cwd" | tr '_-' '  ' | tr -cd 'A-Za-z0-9 .')"
if [ "${TTS_PREFIX:-1}" != "0" ] && [ -n "$project" ]; then
  spoken="In $project. $spoken"
fi

# Thread title for the panel: the session's custom title in the transcript, else the name the
# app keeps in ~/.claude/sessions, else the folder name.
transcript="$(printf '%s' "$input" | jq -r '.transcript_path // empty')"
title=""
if [ "$agent" = "OpenCode" ]; then
  title="$(printf '%s' "$input" | jq -r '.title // empty')"
fi
if [ -z "$title" ] && [ -n "$transcript" ] && [ -f "$transcript" ]; then
  title="$(grep -a '"type":"custom-title"' "$transcript" 2>/dev/null | tail -1 | jq -r '.customTitle // empty' 2>/dev/null)"
fi
if [ -z "$title" ]; then
  title="$(cat "$HOME"/.claude/sessions/*.json 2>/dev/null | jq -r --arg s "$session" 'select(.sessionId==$s) | .name // empty' 2>/dev/null | head -1)"
fi
[ -n "$title" ] || title="$project"
# Other apps: say which one is talking (no thread titles or deep links available for them).
[ "$agent" = "Claude" ] || title="$agent · ${title:-$project}"

# Deep link that opens this thread in the Claude desktop app (panel click target). Only desktop
# sessions have a hostSessionId; terminal sessions get no link.
link=""
host="$(cat "$HOME"/.claude/sessions/*.json 2>/dev/null | jq -r --arg s "$session" 'select(.sessionId==$s) | .hostSessionId // empty' 2>/dev/null | head -1)"
case "$host" in local_[A-Za-z0-9-]*) link="claude://code/continue?session=$host" ;; esac

tmpdir="${TMPDIR:-/tmp}"
tmpdir="${tmpdir%/}"
lock="$tmpdir/claude-tts.lock"            # global: whoever holds it is speaking
genfile="$tmpdir/claude-tts-$session.gen" # latest reply token for this session
sayfile="$tmpdir/claude-tts-$session.say" # pid of this session's current say

token="$$-$(date +%s)"

# Replace this session's older reply: stop it if speaking, and invalidate it if waiting.
printf '%s' "$token" > "$genfile"
if [ -f "$sayfile" ]; then
  old="$(cat "$sayfile" 2>/dev/null)"
  if [ -n "$old" ] && [ "$(ps -p "$old" -o comm= 2>/dev/null)" = "say" ]; then
    kill "$old" 2>/dev/null
  fi
fi

# Queue entry: a newer reply from the same session that is still WAITING keeps its place in line.
mkdir -p "$QDIR"
qfile=""; enq=""
for existing in "$QDIR"/*-"$session".json; do
  [ -e "$existing" ] || continue
  opid="$(jq -r '.workerPid // 0' "$existing" 2>/dev/null)"
  if kill -0 "$opid" 2>/dev/null; then
    qfile="$existing"; enq="$(jq -r '.enqueuedAt // empty' "$existing" 2>/dev/null)"
  fi
  break
done
if [ -z "$qfile" ] || [ -z "$enq" ]; then
  enq="$(now_ms)"
  qfile="$QDIR/$(printf '%013d' "$enq")-$session.json"
fi

launch_panel

# One `say` per short chunk (see make_chunks); if chunking fails, speak the whole text.
chunks="$(make_chunks "$spoken")"
[ -n "$chunks" ] || chunks="$spoken"

TTS_WORKER=1 W_LOCK="$lock" W_GEN="$genfile" W_TOKEN="$token" W_SAY="$sayfile" \
  W_TEXT="$chunks" W_VOICE="${SAY_VOICE:-}" W_RATE="${SAY_RATE:-}" \
  W_TITLE="$title" W_PROJECT="$project" W_EXCERPT="$excerpt" W_SESSION="$session" W_LINK="$link" \
  W_QFILE="$qfile" W_ENQ="$enq" \
  nohup bash "${BASH_SOURCE[0]}" </dev/null >/dev/null 2>&1 &
disown 2>/dev/null
exit 0
