#!/usr/bin/env bash
# Shared by speak-summary.sh and tts (source it, do not run it):
# settings, log, history, hold checks and the optional Sarvam voice.

STATE="$HOME/.claude/tts-state"
QDIR="$STATE/queue"
CUR="$STATE/current.json"
HIST="$STATE/history"
LOG="$STATE/log"
CONF="$HOME/.claude/tts-config"
OFF="$HOME/.claude/tts-off"

TTS_KEYS="SAY_VOICE SAY_RATE TTS_MAX_CHARS TTS_CHUNK_CHARS TTS_PREFIX TTS_HOLD TTS_ENGINE \
TTS_SARVAM_KEY_VAR TTS_SARVAM_MODEL TTS_SARVAM_SPEAKER TTS_SARVAM_PACE"

# Fill in settings that the environment (or the payload) did not set from ~/.claude/tts-config.
# The file holds one KEY=value per line. Only the keys above are read; nothing in it is executed.
load_config() {
  [ -f "$CONF" ] || return 0
  local line key val
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ ^[[:space:]]*([A-Z_]+)=(.*)$ ]] || continue
    key="${BASH_REMATCH[1]}"
    val="${BASH_REMATCH[2]}"
    case " $TTS_KEYS " in *" $key "*) ;; *) continue ;; esac
    val="${val%"${val##*[![:space:]]}"}"
    case "$val" in
      \"*\") val="${val#\"}"; val="${val%\"}" ;;
      \'*\') val="${val#\'}"; val="${val%\'}" ;;
    esac
    [ -n "${!key:-}" ] || export "$key=$val"
  done < "$CONF"
}

now_ms() { perl -MTime::HiRes=time -e 'printf "%d", time*1000'; }

# One line per hook call: time, app, outcome. Never any reply text. Keeps the last 500.
log_line() {
  mkdir -p "$STATE"
  printf '%s\t%s\t%s\n' "$(date '+%F %T')" "$1" "$2" >> "$LOG"
  if [ "$(wc -l < "$LOG")" -gt 500 ]; then
    tail -n 500 "$LOG" > "$LOG.tmp.$$" && mv "$LOG.tmp.$$" "$LOG"
  fi
}

# Why speech should be held right now: prints "call" or "locked"; fails when it should not be.
hold_reason() {
  local hold="${TTS_HOLD:-call,locked}"
  hold=",${hold// /},"
  case "$hold" in *,off,*) return 1 ;; esac
  # A microphone in use shows up as an audio-in power assertion.
  case "$hold" in
    *,call,*) if pmset -g assertions 2>/dev/null | grep -q 'audio-in'; then echo call; return 0; fi ;;
  esac
  case "$hold" in
    *,locked,*)
      if ioreg -n Root -d1 -w0 2>/dev/null | grep -q '"CGSSessionScreenIsLocked" *= *Yes'; then
        echo locked
        return 0
      fi ;;
  esac
  return 1
}

hold_words() { case "$1" in call) echo "on a call" ;; locked) echo "screen locked" ;; *) echo "$1" ;; esac; }

is_player() {
  local c
  c="$(ps -p "$1" -o comm= 2>/dev/null)"
  case "${c##*/}" in say|afplay) return 0 ;; esac
  return 1
}

# --- History: one private file per summary, history/<ms>-<session>.json ----------------------
# status: waiting, spoken, missed, replaced, skipped, stopped.

hist_get() { jq -r --arg k "$2" '.[$k] // empty' "$1" 2>/dev/null; }

hist_set() {
  ( umask 077; jq --arg s "$2" '.status = $s' "$1" > "$1.tmp.$$" && mv "$1.tmp.$$" "$1" ) 2>/dev/null
}

# Record the outcome of a summary that is still waiting; never overwrite a final status.
hist_finish() {
  [ -n "${1:-}" ] && [ -f "$1" ] && [ "$(hist_get "$1" status)" = waiting ] && hist_set "$1" "$2"
  return 0
}

hist_list() { ls "$HIST"/*.json 2>/dev/null | sort -r; }   # newest first

hist_missed_count() {
  local n=0 f
  for f in "$HIST"/*.json; do
    [ -e "$f" ] && [ "$(hist_get "$f" status)" = missed ] && n=$((n + 1))
  done
  echo "$n"
}

# hist_add <ms> <session> <title> <project> <link> <excerpt> <text> <agent>   prints the path
hist_add() {
  local f="$HIST/$1-$2.json" old
  ( umask 077; mkdir -p "$HIST" )
  chmod 700 "$HIST"
  # A newer summary from a thread makes its earlier missed one stale.
  for old in "$HIST"/*-"$2".json; do
    [ -e "$old" ] && [ "$(hist_get "$old" status)" = missed ] && hist_set "$old" replaced
  done
  ( umask 077
    jq -n --argjson at "$1" --arg session "$2" --arg title "$3" --arg project "$4" \
          --arg link "$5" --arg excerpt "$6" --arg text "$7" --arg agent "$8" \
      '{at:$at,session:$session,agent:$agent,title:$title,project:$project,link:$link,
        excerpt:$excerpt,text:$text,status:"waiting"}' > "$f" )
  # Keep at most 50 summaries, none older than 7 days.
  find "$HIST" -maxdepth 1 -name '*.json' -mmin +10080 -delete 2>/dev/null
  hist_list | tail -n +51 | while IFS= read -r old; do rm -f "$old"; done
  printf '%s' "$f"
}

# --- Sarvam voice (opt-in: TTS_ENGINE=sarvam) -------------------------------------------------

# The key stays in your environment; nothing writes it to disk. Apps opened from the Dock do not
# see shell exports, so fall back to asking the login shell.
sarvam_key() {
  local var="${TTS_SARVAM_KEY_VAR:-SARVAM_API_KEY}" v
  case "$var" in ''|[0-9]*|*[!A-Za-z0-9_]*) return 1 ;; esac
  v="${!var:-}"
  if [ -z "$v" ]; then
    v="$(perl -e 'alarm 5; exec @ARGV' "${SHELL:-/bin/zsh}" -ilc \
          "printf '\\n__TTSKEY__%s\\n' \"\$$var\"" </dev/null 2>/dev/null \
        | sed -n 's/^__TTSKEY__//p' | tail -1)"
  fi
  [ -n "$v" ] && printf '%s' "$v"
}

# sarvam_synth <key> <text> <out prefix>   writes <prefix>.mp3 on success and <prefix>.code always
sarvam_synth() {
  local lang=en-IN code
  printf '%s' "$2" | perl -CSD -0777 -ne 'exit(/\p{Devanagari}/ ? 0 : 1)' && lang=hi-IN
  jq -n --arg t "$2" --arg l "$lang" --arg m "${TTS_SARVAM_MODEL:-bulbul:v4-flash}" \
        --arg s "${TTS_SARVAM_SPEAKER:-shubh_enhi_ads}" --arg p "${TTS_SARVAM_PACE:-1}" \
    '{text:$t, language_code:$l, model:$m, speaker:$s, pace:(($p|tonumber?) // 1),
      output_audio_codec:"mp3"}' > "$3.req"
  # The key goes to curl on stdin, so it never appears in the process list.
  code="$(printf 'header = "api-subscription-key: %s"\n' "$1" \
    | curl -sS --config - --max-time 8 -H 'Content-Type: application/json' \
        --data-binary "@$3.req" -o "$3.mp3" -w '%{http_code}' \
        https://api.sarvam.ai/text-to-speech/stream 2>/dev/null)"
  [ "$code" = 200 ] && [ -s "$3.mp3" ] || rm -f "$3.mp3"
  printf '%s' "${code:-000}" > "$3.code"
  rm -f "$3.req"
}
