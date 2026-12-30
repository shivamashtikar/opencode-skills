#!/usr/bin/env bash
# Silent end-to-end tests for agent-tts: a temporary HOME plus fake say, afplay, curl, pmset,
# ioreg and launchctl, so nothing is heard, sent or changed outside the temporary folder.
#   ./tests/run.sh            run everything
#   ./tests/run.sh fixes      only the sections whose name matches
set -u

SRC="$(cd "$(dirname "$0")/.." && pwd)"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/agent-tts-test.XXXXXX")"
ROOT="$(cd "$ROOT" && pwd -P)"
ONLY="${1:-}"
PASS=0
FAIL=0
N=0

# Settings from the caller's shell must not leak into the tests.
unset SAY_VOICE SAY_RATE TTS_MAX_CHARS TTS_CHUNK_CHARS TTS_PREFIX TTS_HOLD TTS_ENGINE \
  TTS_MAX_WAIT TTS_SARVAM_KEY_VAR TTS_SARVAM_MODEL TTS_SARVAM_SPEAKER TTS_SARVAM_PACE \
  TTS_WORKER TTS_RELAYED TTS_REPLAY SARVAM_API_KEY SHIVAM_SARVAM_API_KEY SARVAM_HOME

BASE_PATH="$PATH"

workers() { pgrep -f "$ROOT/.*/hooks/speak-summary.sh" 2>/dev/null; }
cleanup() {
  local p
  for p in $(workers); do kill "$p" 2>/dev/null; done
  rm -rf "$ROOT"
}
trap cleanup EXIT

fake() { # name, body
  printf '#!/bin/bash\n%s\n' "$2" > "$FAKE/bin/$1"
  chmod +x "$FAKE/bin/$1"
}

# A fresh HOME, TMPDIR and set of fakes for one test.
new_env() {
  N=$((N + 1))
  local dir="$ROOT/t$N"
  export HOME="$dir/home" TMPDIR="$dir/tmp" FAKE="$dir/fake"
  mkdir -p "$HOME/.claude/hooks" "$TMPDIR" "$FAKE/bin"
  local f
  for f in speak-summary.sh tts tts-lib.sh; do
    [ -f "$SRC/$f" ] && cp "$SRC/$f" "$HOME/.claude/hooks/$f"
  done
  chmod +x "$HOME/.claude/hooks/"* 2>/dev/null
  : > "$FAKE/said.log"
  : > "$FAKE/pmset"
  : > "$FAKE/ioreg"
  : > "$FAKE/curl.log"
  : > "$FAKE/played.log"
  echo 200 > "$FAKE/curl.code"

  fake say 'echo "$*" >> "$FAKE/say.args"; cat >> "$FAKE/said.log"; exec -a say /bin/sleep "${FAKE_SAY_SECS:-0.05}"'
  fake afplay 'echo "$1" >> "$FAKE/played.log"; exec -a afplay /bin/sleep "${FAKE_SAY_SECS:-0.05}"'
  fake pmset 'cat "$FAKE/pmset"'
  fake ioreg 'cat "$FAKE/ioreg"'
  fake launchctl 'echo Aqua'
  # Never let a test signal the real `say`.
  fake pkill 'case " $* " in *" -x "*) exit 1 ;; esac; exec /usr/bin/pkill "$@"'
  fake curl '
out=""; data=""; prev=""
for a in "$@"; do
  [ "$prev" = "-o" ] && out="$a"
  [ "$prev" = "--data-binary" ] && data="${a#@}"
  prev="$a"
done
cat >> "$FAKE/curl.stdin"
echo "$*" >> "$FAKE/curl.args"
[ -n "$data" ] && { cat "$data" >> "$FAKE/curl.log"; echo >> "$FAKE/curl.log"; }
code="$(cat "$FAKE/curl.code")"
if [ "$code" = timeout ]; then printf 000; exit 28; fi
[ -n "$out" ] && printf "fake-audio" > "$out"
printf "%s" "$code"'
  fake zsh 'exit 0'
  export PATH="$FAKE/bin:$BASE_PATH" SHELL="$FAKE/bin/zsh"
  unset FAKE_SAY_SECS
}

hooks() { echo "$HOME/.claude/hooks"; }
run_hook() { printf '%s' "$1" | bash "$HOME/.claude/hooks/speak-summary.sh"; }
tts() { bash "$HOME/.claude/hooks/tts" "$@"; }

wait_idle() {
  local i=0
  sleep 0.3
  while [ -n "$(workers)" ]; do
    sleep 0.1
    i=$((i + 1))
    [ "$i" -gt 200 ] && { echo "    (timed out waiting for workers)"; break; }
  done
}

said() { cat "$FAKE/said.log"; }
said_count() { grep -c . "$FAKE/said.log"; }

check() { # description, command...
  local d="$1"; shift
  if "$@" >/dev/null 2>&1; then
    PASS=$((PASS + 1)); echo "  ok    $d"
  else
    FAIL=$((FAIL + 1)); echo "  FAIL  $d"
    echo "        said: $(said | head -5 | tr '\n' '|')"
  fi
}
eq() { [ "$1" = "$2" ]; }
has() { case "$1" in *"$2"*) return 0 ;; *) return 1 ;; esac; }
hasnt() { ! has "$1" "$2"; }

section() {
  [ -z "$ONLY" ] || case "$1" in *"$ONLY"*) ;; *) return 1 ;; esac
  echo "== $1"
}

claude_payload() { # session, text
  jq -nc --arg s "$1" --arg t "$2" '{hook_event_name:"Stop",session_id:$s,cwd:"/w/my-proj",last_assistant_message:$t}'
}
M='🔊 **Spoken:**'

# ---------------------------------------------------------------------------
if section "payloads"; then
  new_env; run_hook "$(claude_payload s1 "$M Hello from Claude.")"; wait_idle
  check "Claude Code speaks once with the project prefix" eq "$(said)" "In my proj. Hello from Claude."

  new_env
  run_hook "$(jq -nc --arg t "$M Hello from Cursor." '{hook_event_name:"afterAgentResponse",conversation_id:"c1",generation_id:"g1",text:$t,workspace_roots:["/w/cur"]}')"
  wait_idle
  printf '{"role":"user","message":{"content":"q"}}\n{"role":"assistant","message":{"content":"%s Hello from Cursor."}}\n' "$M" > "$TMPDIR/tr.jsonl"
  run_hook "$(jq -nc --arg p "$TMPDIR/tr.jsonl" '{hook_event_name:"stop",conversation_id:"c1",generation_id:"g1",status:"completed",transcript_path:$p,workspace_roots:["/w/cur"]}')"
  wait_idle
  check "Cursor speaks once across afterAgentResponse and stop" eq "$(said)" "In cur. Hello from Cursor."

  new_env
  run_hook "$(jq -nc --arg t "$M Hello from Grok." '{sessionId:"g1",lastAssistantMessage:$t,workspaceRoot:"/w/grok"}')"
  wait_idle
  check "Grok Build speaks" eq "$(said)" "In grok. Hello from Grok."

  new_env
  run_hook "$(jq -nc --arg t "$M Hello from OpenCode." '{app:"opencode",session_id:"o1",cwd:"/w/oc",title:"T",last_assistant_message:$t,say_voice:"Rishi",tts_prefix:"0"}')"
  wait_idle
  check "OpenCode speaks, without prefix when asked" eq "$(said)" "Hello from OpenCode."
  check "OpenCode voice is passed to say" has "$(cat "$FAKE/say.args")" "-v Rishi"

  new_env
  run_hook "$(jq -nc --arg t "$M Hello from Sarvam Code." '{hook_event_name:"Stop",session_id:"k1",turn_id:"u1",cwd:"/w/sc",last_assistant_message:$t}')"
  wait_idle
  check "Sarvam Code speaks" eq "$(said)" "In sc. Hello from Sarvam Code."

  new_env; run_hook "$(claude_payload s1 "No marker here.")"; wait_idle
  check "no marker is silent" eq "$(said_count)" 0
  new_env; touch "$HOME/.claude/tts-off"; run_hook "$(claude_payload s1 "$M Muted.")"; wait_idle
  check "mute is silent" eq "$(said_count)" 0
  new_env
  run_hook "$(claude_payload s1 "$M Loop." | jq -c '. + {stop_hook_active:true}')"; wait_idle
  check "stop_hook_active is silent" eq "$(said_count)" 0
fi

# ---------------------------------------------------------------------------
if section "fixes"; then
  new_env; run_hook "$(claude_payload s1 "The hook looks for \`$M\` at the end. I ran the tests.")"; wait_idle
  check "a marker mentioned mid-sentence is ignored" eq "$(said_count)" 0

  new_env; run_hook "$(claude_payload s1 $'```\n'"$M"$' in a code block\n```\nDone.')"; wait_idle
  check "a marker inside a code block is ignored" eq "$(said_count)" 0

  new_env; run_hook "$(claude_payload s1 "Body."$'\n\n'"$M All done."$'\n\n## Appendix\nLong table')"; wait_idle
  check "text after the spoken paragraph is not read" eq "$(said)" "In my proj. All done."

  new_env; run_hook "$(claude_payload s1 "$M"$'\n\nOn its own line.')"; wait_idle
  check "marker on its own line still works" eq "$(said)" "In my proj. On its own line."

  new_env
  printf '%s' "$(claude_payload s1 "$M नमस्ते दुनिया")" \
    | env -i PATH="$PATH" HOME="$HOME" TMPDIR="$TMPDIR" FAKE="$FAKE" TTS_MAX_CHARS=4 TTS_PREFIX=0 bash "$(hooks)/speak-summary.sh"
  wait_idle
  check "long text is cut by characters without a locale" eq "$(said)" "नमस्"

  new_env
  printf 'SAY_VOICE=Rishi\nSAY_RATE="190"\nTTS_PREFIX=0\nBOGUS=$(touch %s/pwned)\n' "$TMPDIR" > "$HOME/.claude/tts-config"
  run_hook "$(claude_payload s1 "$M Configured.")"; wait_idle
  check "tts-config sets voice, rate and prefix" eq "$(said)|$(cat "$FAKE/say.args")" "Configured.|-f - -v Rishi -r 190"
  check "tts-config is parsed, never executed" test ! -e "$TMPDIR/pwned"

  new_env
  echo 'SAY_VOICE=Rishi' > "$HOME/.claude/tts-config"
  SAY_VOICE=Samantha run_hook "$(claude_payload s1 "$M Env wins.")"; wait_idle
  check "environment beats tts-config" has "$(cat "$FAKE/say.args")" "-v Samantha"

  new_env
  fake launchctl 'echo Background'
  fake open 'cp "$4" "$FAKE/relayed.json"'
  mkdir -p "$(hooks)/tts-relay.app"
  SAY_VOICE=Rishi TTS_PREFIX=0 run_hook "$(claude_payload s1 "$M Relayed.")"
  check "voice and prefix travel through the relay" eq "$(jq -r '"\(.say_voice) \(.tts_prefix)"' "$FAKE/relayed.json")" "Rishi 0"

  new_env
  touch -t 202001010000 "$TMPDIR/claude-tts-old.gen" "$TMPDIR/claude-tts-old.say" "$TMPDIR/agent-tts-payload-old.json" "$TMPDIR/unrelated.txt"
  run_hook "$(claude_payload s1 "$M Sweep.")"; wait_idle
  check "old temp files of ours are removed" test ! -e "$TMPDIR/claude-tts-old.gen" -a ! -e "$TMPDIR/claude-tts-old.say" -a ! -e "$TMPDIR/agent-tts-payload-old.json"
  check "other people's temp files are left alone" test -e "$TMPDIR/unrelated.txt"
fi

# ---------------------------------------------------------------------------
# The remaining sections are sourced so they can use the helpers above.
for extra in "$SRC"/tests/cases-*.sh; do
  [ -f "$extra" ] && . "$extra"
done

echo
echo "passed $PASS, failed $FAIL"
[ "$FAIL" = 0 ]
