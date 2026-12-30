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
# Held, not spoken: while muted, while the microphone is in use (a call) and while the screen is
# locked. Held summaries are kept in history; play them with `tts replay missed`.
#
# Controls: see `tts` (pause, next, mute, replay, history, doctor, ...).
# Settings: environment, then payload, then ~/.claude/tts-config (KEY=value lines):
#   SAY_VOICE (e.g. Rishi), SAY_RATE (words per minute), TTS_MAX_CHARS (default 1500),
#   TTS_PREFIX=0 (no project prefix), TTS_HOLD (call,locked | call | off), TTS_ENGINE=sarvam
#   OpenCode sends say_voice, say_rate, tts_max_chars and tts_prefix as payload fields because
#   the relayed process does not inherit the server's environment.
#
# State (read by the floating panel ~/.claude/hooks/tts-panel and by ~/.claude/hooks/tts):
#   ~/.claude/tts-state/current.json        who is speaking now + the player's pid
#   ~/.claude/tts-state/queue/<ms>-<session>.json   one file per waiting summary; the file name
#     sorts oldest first, and a worker only takes the lock when its file is the oldest live one.
#   ~/.claude/tts-state/history/            recent summaries and what happened to each
#   ~/.claude/tts-state/log                 one line per hook call (no reply text)
set -u
export LC_ALL=en_US.UTF-8   # so lengths and cuts count characters, not bytes

HOOKDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="$HOOKDIR/$(basename "${BASH_SOURCE[0]}")"
LIB="$HOOKDIR/tts-lib.sh"
# A --link install made before tts-lib.sh existed: find it next to the real script.
[ -f "$LIB" ] || LIB="$(dirname "$(readlink "$SELF")")/tts-lib.sh"
# shellcheck source=tts-lib.sh
. "$LIB" || exit 0

PANEL="$HOME/.claude/hooks/tts-panel/tts-panel"
SPLIT="$HOME/.claude/hooks/tts-split/tts-split"

# Start the floating panel if it is not already running (it quits itself when idle). It must not
# inherit this call's settings or worker variables, because its buttons run `tts`.
launch_panel() {
  if [ -x "$PANEL" ] && ! pgrep -x tts-panel >/dev/null 2>&1; then
    (
      unset TTS_WORKER TTS_REPLAY $TTS_KEYS
      nohup "$PANEL" </dev/null >/dev/null 2>&1 &
    )
  fi
  return 0
}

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

# Remove our own leftovers that are more than a day old.
sweep_old() {
  local tmp="${TMPDIR:-/tmp}"
  find "${tmp%/}/" -maxdepth 1 \( -name 'claude-tts-*.gen' -o -name 'claude-tts-*.say' \
    -o -name 'agent-tts-payload-*' -o -name 'agent-tts-relay-*' -o -name 'agent-tts-audio.*' \) \
    -mmin +1440 -exec rm -rf {} + 2>/dev/null
  find "$STATE" -maxdepth 1 \( -name 'cursor-*.spoken' -o -name 'skip.*' -o -name 'held.*' \) \
    -mmin +10080 -delete 2>/dev/null
}

# --- Worker mode: started detached by the hook below; waits for its turn, then speaks. ---
if [ "${TTS_WORKER:-}" = "1" ]; then
  mkdir -p "$QDIR"
  held=0 logged=0 watchdog="" prefetch="" adir="" note=""

  cleanup() {
    [ -n "$watchdog" ] && kill "$watchdog" 2>/dev/null
    [ -n "$prefetch" ] && kill "$prefetch" 2>/dev/null
    [ -n "$adir" ] && rm -rf "$adir"
    if [ "$logged" = 0 ]; then   # killed from outside (tts stop / mute)
      if [ -e "$OFF" ]; then hist_finish "$W_HIST" missed; else hist_finish "$W_HIST" stopped; fi
      log_line "$W_AGENT" "stopped"
    fi
    if [ "$held" = 1 ]; then   # state file before lock, so a successor's file is never deleted
      rm -f "$CUR" "$STATE/paused" "$STATE/skip.$$" "$STATE/held.$$"
      rm -f "$W_LOCK"
    fi
    if [ -f "$W_QFILE" ] && [ "$(jq -r '.workerPid // empty' "$W_QFILE" 2>/dev/null)" = "$$" ]; then
      rm -f "$W_QFILE"   # only our own entry, never a newer reply's
    fi
  }
  trap cleanup EXIT

  # finish <history status> <log outcome>
  finish() {
    hist_finish "$W_HIST" "$1"
    log_line "$W_AGENT" "$2${note:+ ($note)}"
    logged=1
    [ "$1" = missed ] && launch_panel   # it shows the missed count once the hold is over
    exit 0
  }

  # Join the queue (the file name carries the arrival time, so plain sorting is FIFO).
  jq -n --arg title "$W_TITLE" --arg project "$W_PROJECT" --arg excerpt "$W_EXCERPT" \
        --arg session "$W_SESSION" --arg link "${W_LINK:-}" --arg hist "$W_HIST" \
        --argjson enq "$W_ENQ" --argjson pid "$$" \
    '{title:$title,project:$project,excerpt:$excerpt,session:$session,link:$link,hist:$hist,enqueuedAt:$enq,workerPid:$pid}' \
    > "$W_QFILE.tmp.$$" && mv "$W_QFILE.tmp.$$" "$W_QFILE"
  sweep_old

  MAX_WAIT="${TTS_MAX_WAIT:-600}"   # seconds a summary may wait in line
  age0=$(( ($(now_ms) - W_ENQ) / 1000 ))

  # Are we the oldest live entry? Also drops entries of dead workers (and hung ones).
  is_head() {
    local now f pid enq; now="$(now_ms)"
    for f in "$QDIR"/*.json; do
      [ -e "$f" ] || continue
      pid="$(jq -r '.workerPid // 0' "$f" 2>/dev/null)"
      enq="$(jq -r '.enqueuedAt // 0' "$f" 2>/dev/null)"
      if ! kill -0 "$pid" 2>/dev/null || [ $(( (now - enq) / 1000 )) -gt $((MAX_WAIT + 60)) ]; then
        rm -f "$f"
        continue
      fi
      [ "$f" = "$W_QFILE" ]
      return
    done
    return 1
  }

  # Wait for our turn. The lock is a file created with noclobber (O_EXCL) holding our pid.
  until is_head && ( set -C; echo "$$" > "$W_LOCK" ) 2>/dev/null; do
    # Superseded by a newer reply from this session while waiting: drop out.
    [ "$(cat "$W_GEN" 2>/dev/null)" = "$W_TOKEN" ] || finish replaced "replaced by a newer reply"
    # Skipped or cleared from the panel / `tts skip|clear` (our entry is gone), or muted: drop out.
    [ -f "$W_QFILE" ] || finish skipped "skipped"
    [ -e "$OFF" ] && finish missed "muted"
    [ $((age0 + SECONDS)) -lt "$MAX_WAIT" ] || finish missed "waited too long in the queue"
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
  [ "$(cat "$W_GEN" 2>/dev/null)" = "$W_TOKEN" ] || finish replaced "replaced by a newer reply"
  [ -e "$OFF" ] && finish missed "muted"
  # A replay was asked for, so it ignores the hold.
  if [ -z "$W_REPLAY" ] && reason="$(hold_reason)"; then finish missed "held: $(hold_words "$reason")"; fi
  rm -f "$W_QFILE"   # we are speaking now, no longer waiting
  rm -f "$STATE/paused" "$STATE/skip.$$" "$STATE/held.$$" "$W_SAY"
  launch_panel

  args=(-f -)
  [ -n "${W_VOICE:-}" ] && args+=(-v "$W_VOICE")
  [ -n "${W_RATE:-}" ] && args+=(-r "$W_RATE")

  engine=say key=""
  if [ "${TTS_ENGINE:-say}" = sarvam ]; then
    if key="$(sarvam_key)"; then
      adir="$(mktemp -d "${TMPDIR:-/tmp}/agent-tts-audio.XXXXXX")" && engine=sarvam
    else
      note="no Sarvam key, used say"
    fi
  fi

  # A call or a screen lock that starts while we are speaking stops the player.
  if [ -z "$W_REPLAY" ]; then
    (
      while kill -0 $$ 2>/dev/null; do
        if reason="$(hold_reason)"; then
          printf '%s' "$reason" > "$STATE/held.$$"
          p="$(cat "$W_SAY" 2>/dev/null)"
          [ -n "$p" ] && is_player "$p" && { kill -CONT "$p"; kill "$p"; } 2>/dev/null
        fi
        sleep 1
      done
    ) &
    watchdog=$!
  fi

  # Why speech must stop, if it must: a newer reply from this session replaced us, Stop was
  # pressed (`tts next` drops skip.<our pid>), speech was muted, or a hold began.
  why_stop() {
    if [ "$(cat "$W_GEN" 2>/dev/null)" != "$W_TOKEN" ]; then echo replaced
    elif [ -e "$STATE/skip.$$" ]; then echo stopped
    elif [ -e "$OFF" ]; then echo muted
    elif [ -e "$STATE/held.$$" ]; then echo held
    else return 1
    fi
  }

  # write_current <chunk index> [player pid]
  write_current() {
    jq -n --arg title "$W_TITLE" --arg project "$W_PROJECT" --arg excerpt "${chunks[$1]}" \
          --arg session "$W_SESSION" --arg link "${W_LINK:-}" --arg hist "$W_HIST" \
          --argjson pid "${2:-null}" --argjson wpid "$$" --argjson started "$started" \
          --argjson chunk "$(($1 + 1))" --argjson chunks "$total" \
      '{title:$title,project:$project,excerpt:$excerpt,session:$session,link:$link,hist:$hist,pid:$pid,workerPid:$wpid,player:"say",startedAt:$started,chunk:$chunk,chunks:$chunks}' \
      > "$CUR.tmp.$$" && mv "$CUR.tmp.$$" "$CUR"
  }

  chunks=()
  while IFS= read -r chunk; do
    [ -n "$chunk" ] && chunks+=("$chunk")
  done <<<"$W_TEXT"
  total=${#chunks[@]}
  started="$(now_ms)"
  i=0 interrupted=0
  while [ "$i" -lt "$total" ]; do
    why_stop >/dev/null && break
    if [ "$engine" = sarvam ]; then
      write_current "$i"   # show it while the audio is fetched
      if [ -n "$prefetch" ]; then wait "$prefetch"; prefetch=""
      else sarvam_synth "$key" "${chunks[$i]}" "$adir/$i"; fi
      if [ ! -f "$adir/$i.mp3" ]; then
        note="Sarvam failed with $(cat "$adir/$i.code" 2>/dev/null), used say"
        engine=say
      elif [ $((i + 1)) -lt "$total" ]; then   # fetch the next one while this one plays
        sarvam_synth "$key" "${chunks[$((i + 1))]}" "$adir/$((i + 1))" &
        prefetch=$!
      fi
    fi
    # Paused between chunks: hold here until resumed (or stopped).
    while [ -e "$STATE/paused" ]; do
      why_stop >/dev/null && break 2
      sleep 0.3
    done
    why_stop >/dev/null && break
    if [ "$engine" = sarvam ]; then
      afplay "$adir/$i.mp3" &
    else
      say "${args[@]}" <<<"${chunks[$i]}" &
    fi
    player=$!
    echo "$player" > "$W_SAY"
    write_current "$i" "$player"
    if wait "$player"; then interrupted=0; else interrupted=1; fi
    i=$((i + 1))
  done

  if [ "$i" -lt "$total" ] || [ "$interrupted" = 1 ]; then
    case "$(why_stop)" in
      replaced) finish replaced "replaced by a newer reply" ;;
      stopped) finish stopped "stopped" ;;
      muted) finish missed "muted" ;;
      held) finish missed "held: $(hold_words "$(cat "$STATE/held.$$" 2>/dev/null)")" ;;
      *) finish stopped "player failed or was stopped" ;;
    esac
  fi
  finish spoken "spoken"
fi

# --- Hook mode (also `tts replay`, which sets TTS_REPLAY to a history file). ---
if ! command -v say >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
  log_line "?" "say or jq is missing"
  exit 0
fi

if [ -n "${TTS_REPLAY:-}" ]; then
  [ -f "$TTS_REPLAY" ] || exit 0
  load_config
  hist="$TTS_REPLAY"
  session="$(hist_get "$hist" session)"
  agent="$(hist_get "$hist" agent)"
  title="$(hist_get "$hist" title)"
  project="$(hist_get "$hist" project)"
  link="$(hist_get "$hist" link)"
  excerpt="$(hist_get "$hist" excerpt)"
  spoken="$(hist_get "$hist" text)"
  [ -n "$spoken" ] || exit 0
  hist_set "$hist" waiting
else
  input="$(cat)"

  # If the agent runs in launchd's Background domain (for example Sarvam Code launched by a
  # service or the desktop app), every child inherits that domain and `say` silently no-ops.
  # Hand the payload to tts-relay.app, which LaunchServices runs in the Aqua login session.
  # The relay sets TTS_RELAYED=1 so the relayed hook proceeds; a terminal (Aqua) hook skips this.
  if [ "${TTS_RELAYED:-}" != "1" ] && [ "$(launchctl managername 2>/dev/null)" != "Aqua" ] \
    && command -v open >/dev/null 2>&1 && [ -d "$HOME/.claude/hooks/tts-relay.app" ]; then
    tmpdir="${TMPDIR:-/tmp}"; tmpdir="${tmpdir%/}"
    payload="$tmpdir/agent-tts-relay-$$-$(date +%s).json"
    _tmux="${TMUX:-}"
    # The relayed process gets none of our environment, so the settings ride in the payload.
    extra="$(jq -nc --arg say_voice "${SAY_VOICE:-}" --arg say_rate "${SAY_RATE:-}" \
                   --arg tts_max_chars "${TTS_MAX_CHARS:-}" --arg tts_prefix "${TTS_PREFIX:-}" \
                   --arg tmux_pane "${TMUX_PANE:-}" --arg tmux_socket "${_tmux%%,*}" \
                   --arg term_program "${TERM_PROGRAM:-}" \
      '{say_voice:$say_voice, say_rate:$say_rate, tts_max_chars:$tts_max_chars, tts_prefix:$tts_prefix,
        tmux_pane:$tmux_pane, tmux_socket:$tmux_socket, term_program:$term_program}
       | with_entries(select(.value != ""))')"
    printf '%s' "$input" | jq -c --argjson extra "${extra:-{\}}" '. + $extra' > "$payload" 2>/dev/null \
      || printf '%s' "$input" > "$payload"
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

  # Per-call tuning from the payload: the relay runs in the GUI login session and cannot inherit
  # the sending process's environment. The environment still wins when set; tts-config fills the
  # rest.
  [ -z "${SAY_VOICE:-}" ] && SAY_VOICE="$(printf '%s' "$input" | jq -r '.say_voice // empty')"
  [ -z "${SAY_RATE:-}" ] && SAY_RATE="$(printf '%s' "$input" | jq -r '.say_rate // empty')"
  [ -z "${TTS_PREFIX:-}" ] && TTS_PREFIX="$(printf '%s' "$input" | jq -r '.tts_prefix // empty')"
  [ -z "${TTS_MAX_CHARS:-}" ] && TTS_MAX_CHARS="$(printf '%s' "$input" | jq -r '.tts_max_chars // empty')"
  load_config
  MAX_CHARS="${TTS_MAX_CHARS:-1500}"

  # Opt-in payload capture for debugging a new app: touch ~/.claude/tts-debug
  suffix=""
  [ "$event" = "afterAgentResponse" ] && suffix="-response"
  [ -e "$HOME/.claude/tts-debug" ] && { mkdir -p "$STATE"; printf '%s\n' "$input" > "$STATE/last-input.$agent$suffix.json"; }

  skip() { log_line "$agent" "$1"; exit 0; }

  [ "$(printf '%s' "$input" | jq -r '(.stop_hook_active // .stopHookActive) // false')" = "true" ] \
    && skip "skipped: stop hook already active"
  # Cursor reports how the turn ended; only speak completed ones.
  [ "$agent" = "Cursor" ] && [ "$(printf '%s' "$input" | jq -r '.status // "completed"')" != "completed" ] \
    && skip "skipped: turn did not complete"
  session="$(printf '%s' "$input" | jq -r '(.session_id // .sessionId // .conversation_id) // "default"' | tr -cd 'A-Za-z0-9_-')"
  cwd="$(printf '%s' "$input" | jq -r '(.cwd // .workspaceRoot // .workspace_roots[0]?) // empty')"
  # Sarvam Code runs background memory-consolidation turns with cwd under $SARVAM_HOME/memories/.
  # They inherit developer_instructions and Stop hooks, so skip them here.
  if [ "$agent" = "Sarvam Code" ]; then
    case "$cwd" in
      "${SARVAM_HOME:-$HOME/.sarvam}/memories/"*|"$HOME/.config/sarvam/memories/"*|"$HOME/.sarvam/memories/"*)
        skip "skipped: memory consolidation" ;;
    esac
  fi
  raw="$(printf '%s' "$input" | jq -r '(.last_assistant_message // .lastAssistantMessage) // empty')"
  # Cursor can call us twice for one reply (afterAgentResponse, then stop). The first call that
  # speaks records the generation id, and stop skips a generation that was already spoken.
  generation="$(printf '%s' "$input" | jq -r '.generation_id // empty')"
  spokenfile="$STATE/cursor-$session.spoken"
  if [ "$event" = "afterAgentResponse" ]; then
    raw="$(printf '%s' "$input" | jq -r '.text // empty')"
  elif [ "$agent" = "Cursor" ] && [ -n "$generation" ] && [ "$(cat "$spokenfile" 2>/dev/null)" = "$generation" ]; then
    skip "skipped: already handled"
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
  [ -n "$raw" ] || skip "no reply text"

  # Take the paragraph after the LAST marker that starts a line: 🔊 optionally followed by
  # **Spoken:** / Spoken:. Code blocks are removed first, so a quoted marker never counts.
  spoken="$(printf '%s' "$raw" | perl -CSD -0777 -ne '
    s/```.*?```//gs;
    if (/(?:\A|.*\n)[ \t>*_#-]*\x{1F50A}[ \t]*\**[ \t]*Spoken[ \t]*:?[ \t]*\**[ \t]*:?\s*(.*)\z/s) {
      my $t = $1;
      $t =~ s/\n[ \t\r]*\n.*//s;
      $t =~ s/\[([^\]]+)\]\([^)]*\)/$1/g;
      $t =~ s{https?://\S+}{link}g;
      $t =~ s/[`*_#>]//g;
      $t =~ s/[\x{1F000}-\x{1FFFF}\x{2190}-\x{21FF}\x{2600}-\x{27BF}\x{FE0F}]//g;
      $t =~ s/\s+/ /g;
      $t =~ s/^\s+|\s+$//g;
      print $t;
    }
  ')"
  [ -n "$spoken" ] || skip "no marker"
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

  # Click target for the popup panel:
  #   - Claude desktop: claude://code/continue?session=<host>
  #   - Tmux pane (Sarvam Code, OpenCode TUI, Claude CLI, Grok CLI): tmux://%<id>[?app=<term>&sock=<sock>]
  #   - Cursor / OpenCode / terminal app: app://<AppName>[?cwd=<encoded>]
  link=""
  host="$(cat "$HOME"/.claude/sessions/*.json 2>/dev/null | jq -r --arg s "$session" 'select(.sessionId==$s) | .hostSessionId // empty' 2>/dev/null | head -1)"
  case "$host" in local_[A-Za-z0-9-]*) link="claude://code/continue?session=$host" ;; esac

  if [ -z "$link" ]; then
    tmux_bin="$(PATH="/opt/homebrew/bin:/usr/local/bin:$PATH" command -v tmux 2>/dev/null || true)"
    tmux_pane="${TMUX_PANE:-$(printf '%s' "$input" | jq -r '.tmux_pane // empty')}"
    _tmux="${TMUX:-}"
    tmux_sock="${_tmux%%,*}"
    [ -n "$tmux_sock" ] || tmux_sock="$(printf '%s' "$input" | jq -r '.tmux_socket // empty')"
    term_prog="${TERM_PROGRAM:-$(printf '%s' "$input" | jq -r '.term_program // empty')}"
    term_app=""
    case "$term_prog" in
      *kitty*|*Kitty*) term_app="kitty" ;;
      *iTerm*) term_app="iTerm" ;;
      *ghostty*|*Ghostty*) term_app="Ghostty" ;;
      *WezTerm*|*wezterm*) term_app="WezTerm" ;;
      *Alacritty*|*alacritty*) term_app="Alacritty" ;;
      *Apple_Terminal*) term_app="Terminal" ;;
    esac

    # OpenCode server and relayed hooks do not inherit TMUX_PANE; match a live tmux pane instead.
    if [ -z "$tmux_pane" ] && [ -n "$tmux_bin" ]; then
      want_cmd=""
      case "$agent" in
        OpenCode) want_cmd="opencode" ;;
        "Sarvam Code") want_cmd="sarvam-code" ;;
      esac
      if [ -n "$want_cmd" ]; then
        panes="$("$tmux_bin" list-panes -a -F '#{pane_id}	#{pane_current_command}	#{pane_current_path}' 2>/dev/null || true)"
        if [ -n "$cwd" ]; then
          tmux_pane="$(printf '%s\n' "$panes" | awk -F '\t' -v c="$want_cmd" -v d="$cwd" '$2==c && $3==d {print $1; exit}')"
        fi
        if [ -z "$tmux_pane" ]; then
          matches="$(printf '%s\n' "$panes" | awk -F '\t' -v c="$want_cmd" '$2==c {print $1}')"
          [ "$(printf '%s\n' "$matches" | grep -c '^%')" -eq 1 ] && tmux_pane="$matches"
        fi
      fi
    fi

    case "$tmux_pane" in
      %[0-9]*)
        link="tmux://$tmux_pane"
        sep="?"
        if [ -n "$term_app" ]; then
          link="${link}${sep}app=$term_app"; sep="&"
        fi
        if [ -n "$tmux_sock" ]; then
          enc_sock="$(jq -rn --arg s "$tmux_sock" '$s|@uri')"
          link="${link}${sep}sock=$enc_sock"
        fi
        ;;
    esac

    if [ -z "$link" ]; then
      if [ "$agent" = "Cursor" ]; then
        link="app://Cursor"
        # Cursor Desktop (Agent Host / Molten) sets MOLTEN_GLASS_* and omits transcript_path.
        # Passing cwd to `open -a Cursor` opens an IDE editor window instead of focusing Desktop,
        # so only attach cwd when the hook came from Cursor IDE.
        if [ -z "${MOLTEN_GLASS_USER_DATA:-}" ] && [ -n "$transcript" ] && [ -n "$cwd" ] && [ -d "$cwd" ]; then
          link="${link}?cwd=$(jq -rn --arg d "$cwd" '$d|@uri')"
        fi
      elif [ "$agent" = "OpenCode" ]; then
        link="app://OpenCode"
      elif [ -n "$term_app" ]; then
        link="app://$term_app"
      fi
    fi
  fi

  hist="$(hist_add "$(now_ms)" "$session" "$title" "$project" "$link" "$excerpt" "$spoken" "$agent")"

  # Muted or held: keep it for later instead of speaking.
  reason=""
  if [ -e "$OFF" ]; then reason="muted"
  elif r="$(hold_reason)"; then reason="held: $(hold_words "$r")"
  fi
  if [ -n "$reason" ]; then
    hist_finish "$hist" missed
    launch_panel
    skip "$reason"
  fi
fi

tmpdir="${TMPDIR:-/tmp}"
tmpdir="${tmpdir%/}"
lock="$tmpdir/claude-tts.lock"            # global: whoever holds it is speaking
genfile="$tmpdir/claude-tts-$session.gen" # latest reply token for this session
sayfile="$tmpdir/claude-tts-$session.say" # pid of this session's current player

token="$$-$(date +%s)"

# Replace this session's older reply: stop it if speaking, and invalidate it if waiting.
printf '%s' "$token" > "$genfile"
if [ -f "$sayfile" ]; then
  old="$(cat "$sayfile" 2>/dev/null)"
  if [ -n "$old" ] && is_player "$old"; then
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
  W_QFILE="$qfile" W_ENQ="$enq" W_HIST="$hist" W_AGENT="$agent" W_REPLAY="${TTS_REPLAY:+1}" \
  nohup bash "$SELF" </dev/null >/dev/null 2>&1 &
disown 2>/dev/null
exit 0
