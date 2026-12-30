# shellcheck shell=bash
# Sourced by run.sh; uses its helpers.

H() { echo "$HOME/.claude/tts-state/history"; }
# statuses of the history entries, oldest first: "spoken missed ..."
statuses() { local f out=""; for f in "$(H)"/*.json; do [ -e "$f" ] && out="$out $(jq -r .status "$f")"; done; echo "${out# }"; }
logged() { cat "$HOME/.claude/tts-state/log" 2>/dev/null; }
mode() { stat -f %Lp "$1"; }
on_call() { echo '  pid 427(coreaudiod): PreventUserIdleSystemSleep  Resources: audio-in BuiltInMicrophoneDevice' > "$FAKE/pmset"; }
locked() { echo '"IOConsoleUsers" = ({"kCGSSessionOnConsoleKey"=Yes,"CGSSessionScreenIsLocked"=Yes})' > "$FAKE/ioreg"; }
started_speaking() { local i=0; while ! grep -q "$1" "$FAKE/said.log" && [ $i -lt 60 ]; do sleep 0.1; i=$((i + 1)); done; }

if section "history"; then
  new_env; run_hook "$(claude_payload s1 "$M First.")"; wait_idle
  check "a spoken summary is recorded" eq "$(statuses)" "spoken"
  check "history is private" eq "$(mode "$(H)") $(mode "$(ls "$(H)"/*.json)")" "700 600"
  check "tts history lists it" has "$(tts history)" "First."
  tts replay >/dev/null; wait_idle
  check "tts replay says it again" eq "$(said_count)" 2
  check "a replay does not add an entry" eq "$(statuses)" "spoken"

  new_env; touch "$HOME/.claude/tts-off"
  run_hook "$(claude_payload a1 "$M Old from A.")"
  run_hook "$(claude_payload b1 "$M Only from B.")"
  run_hook "$(claude_payload a1 "$M New from A.")"
  check "muted replies are kept as missed, older ones of a thread replaced" eq "$(statuses)" "replaced missed missed"
  check "replay is refused while muted" has "$(tts replay)" "muted"
  tts unmute >/dev/null; tts replay missed >/dev/null; wait_idle
  check "replay missed plays the newest per thread, oldest first" eq "$(said | tr '\n' '|')" "In my proj. Only from B.|In my proj. New from A.|"
  check "nothing stays missed afterwards" eq "$(statuses)" "replaced spoken spoken"

  new_env; touch "$HOME/.claude/tts-off"; run_hook "$(claude_payload s1 "$M Gone.")"
  tts dismiss >/dev/null
  check "dismiss clears the missed ones" eq "$(statuses)" "skipped"

  new_env; mkdir -p "$(H)"
  for i in $(seq 100 154); do echo '{"status":"spoken"}' > "$(H)/1000000000$i-old.json"; done
  run_hook "$(claude_payload s1 "$M Newest.")"; wait_idle
  check "history keeps 50 entries" eq "$(ls "$(H)" | wc -l | tr -d ' ')" 50

  new_env; export FAKE_SAY_SECS=3
  run_hook "$(claude_payload s1 "$M Long one.")"; started_speaking "Long one"
  TTS_MAX_WAIT=1 run_hook "$(claude_payload s2 "$M Waits too long.")"; wait_idle
  check "a summary that waits too long is missed, not dropped" eq "$(statuses)" "spoken missed"

  new_env; export FAKE_SAY_SECS=3
  run_hook "$(claude_payload s1 "$M Older.")"; started_speaking "Older"
  run_hook "$(claude_payload s1 "$M Newer.")"; wait_idle
  check "a newer reply replaces the one being spoken" eq "$(statuses)" "replaced spoken"

  new_env; export FAKE_SAY_SECS=4
  run_hook "$(claude_payload s1 "$M Stop me.")"; started_speaking "Stop me"
  tts next >/dev/null; wait_idle
  check "tts next marks it stopped" eq "$(statuses)" "stopped"

  new_env; export FAKE_SAY_SECS=4
  run_hook "$(claude_payload s1 "$M Current.")"; started_speaking "Current"
  run_hook "$(claude_payload s2 "$M Queued.")"; sleep 0.8
  tts stop >/dev/null; wait_idle
  check "tts stop marks current stopped and queued skipped" eq "$(statuses)" "stopped skipped"

  new_env; export FAKE_SAY_SECS=4
  run_hook "$(claude_payload s1 "$M Current.")"; started_speaking "Current"
  run_hook "$(claude_payload s2 "$M Queued.")"; sleep 0.8
  tts mute >/dev/null; wait_idle
  check "tts mute marks both as missed" eq "$(statuses)" "missed missed"

  new_env; export FAKE_SAY_SECS=3
  run_hook "$(claude_payload s1 "$M Current.")"; started_speaking "Current"
  run_hook "$(claude_payload s2 "$M Queued.")"; sleep 0.8
  tts skip s2 >/dev/null; wait_idle
  check "tts skip drops the queued one" eq "$(statuses)|$(said_count)" "spoken skipped|1"
fi

# ---------------------------------------------------------------------------
if section "hold"; then
  new_env; on_call; run_hook "$(claude_payload s1 "$M During a call.")"; wait_idle
  check "silent while the microphone is in use" eq "$(said_count)|$(statuses)" "0|missed"
  check "the log says why" has "$(logged)" "held: on a call"

  new_env; locked; run_hook "$(claude_payload s1 "$M While away.")"; wait_idle
  check "silent while the screen is locked" eq "$(said_count)|$(statuses)" "0|missed"

  new_env; echo 'Resources: audio-out BuiltInSpeakerDevice' > "$FAKE/pmset"
  run_hook "$(claude_payload s1 "$M Music playing.")"; wait_idle
  check "audio output alone does not hold" eq "$(statuses)" "spoken"

  new_env; on_call; TTS_HOLD=off run_hook "$(claude_payload s1 "$M Hold off.")"; wait_idle
  check "TTS_HOLD=off speaks on a call" eq "$(statuses)" "spoken"

  new_env; locked; echo 'TTS_HOLD=call' > "$HOME/.claude/tts-config"
  run_hook "$(claude_payload s1 "$M Calls only.")"; wait_idle
  check "TTS_HOLD=call ignores the lock" eq "$(statuses)" "spoken"

  new_env; export FAKE_SAY_SECS=8
  run_hook "$(claude_payload s1 "$M Call starts now.")"; started_speaking "Call starts"
  t0=$SECONDS; on_call; wait_idle
  check "a call that starts mid-summary stops it" eq "$(statuses)" "missed"
  check "it stops within a few seconds" test $((SECONDS - t0)) -le 4

  new_env; export FAKE_SAY_SECS=2
  run_hook "$(claude_payload s1 "$M Speaking.")"; started_speaking "Speaking"
  run_hook "$(claude_payload s2 "$M Still waiting.")"; sleep 0.5; on_call; wait_idle
  check "a call holds the queued ones too" eq "$(statuses)|$(said_count)" "missed missed|1"

  new_env; on_call; run_hook "$(claude_payload s1 "$M Play anyway.")"
  tts replay >/dev/null; wait_idle
  check "a replay you ask for ignores the hold" eq "$(statuses)|$(said_count)" "spoken|1"
  check "tts hold-state reports the call" eq "$(tts hold-state)" "call"
fi

# ---------------------------------------------------------------------------
if section "doctor"; then
  new_env
  run_hook "$(claude_payload s1 "Nothing to say.")"
  run_hook "$(claude_payload s1 "$M Private words here.")"; wait_idle
  check "the log has one line per call" eq "$(logged | cut -f2,3 | tr '\t\n' ' |')" "Claude no marker|Claude spoken|"
  check "the log holds no reply text" hasnt "$(logged)" "Private words"

  new_env; mkdir -p "$HOME/.claude/tts-state"; seq 1 600 > "$HOME/.claude/tts-state/log"
  run_hook "$(claude_payload s1 "Nothing.")"
  check "the log is capped at 500 lines" eq "$(logged | wc -l | tr -d ' ')" 500

  new_env; mkdir -p "$HOME/.config/opencode" "$HOME/.cursor"
  echo '{"plugins":["x"],"provider":{"p":{"apiKey":"SECRET123"}}}' > "$HOME/.config/opencode/opencode.json"
  echo '{"hooks":{"afterAgentResponse":[{"command":"/x/speak-summary.sh"}]}}' > "$HOME/.cursor/hooks.json"
  out="$(tts doctor)"
  check "doctor sees a registered hook" has "$out" "Cursor: hook registered"
  check "doctor sees a missing one" has "$out" "FIX   OpenCode"
  check "doctor never prints config secrets" hasnt "$out" "SECRET123"

  new_env; out="$(tts test)"; wait_idle
  check "tts test speaks" eq "$(said)|$out" "This is a test of the spoken summaries.|sent: you should hear it now"
  new_env; on_call; out="$(tts test)"
  check "tts test says why it was silent" has "$out" "on a call"
fi

# ---------------------------------------------------------------------------
if section "sarvam"; then
  sarvam_env() { new_env; printf 'TTS_ENGINE=sarvam\nTTS_PREFIX=0\n' > "$HOME/.claude/tts-config"; }
  played() { grep -c . "$FAKE/played.log"; }

  sarvam_env; SARVAM_API_KEY=k-123 run_hook "$(claude_payload s1 "$M Hello there.")"; wait_idle
  check "Sarvam audio is played instead of say" eq "$(played)|$(said_count)|$(statuses)" "1|0|spoken"
  check "request names model, speaker and language" eq "$(jq -r '"\(.model) \(.speaker) \(.language_code) \(.text)"' "$FAKE/curl.log")" "bulbul:v4-flash shubh_enhi_ads en-IN Hello there."
  check "the key goes on stdin" has "$(cat "$FAKE/curl.stdin")" "k-123"
  check "the key is not on the command line" hasnt "$(cat "$FAKE/curl.args")" "k-123"
  check "audio files are removed afterwards" eq "$(ls -d "$TMPDIR"/agent-tts-audio.* 2>/dev/null | wc -l | tr -d ' ')" 0

  sarvam_env; SARVAM_API_KEY=k run_hook "$(claude_payload s1 "$M नमस्ते दुनिया")"; wait_idle
  check "Devanagari is sent as hi-IN" eq "$(jq -r .language_code "$FAKE/curl.log")" "hi-IN"

  sarvam_env; SARVAM_API_KEY=k TTS_CHUNK_CHARS=12 run_hook "$(claude_payload s1 "$M One here. Two here. Three here.")"; wait_idle
  check "each chunk is fetched and played in order" eq "$(played)|$(jq -r .text "$FAKE/curl.log" | tr '\n' '|')" "3|One here.|Two here.|Three here.|"

  sarvam_env; echo 403 > "$FAKE/curl.code"; SARVAM_API_KEY=k run_hook "$(claude_payload s1 "$M Rejected key.")"; wait_idle
  check "an API error falls back to say" eq "$(said)|$(played)" "Rejected key.|0"
  check "the log says why" has "$(logged)" "Sarvam failed with 403"

  sarvam_env; echo timeout > "$FAKE/curl.code"; SARVAM_API_KEY=k run_hook "$(claude_payload s1 "$M Slow network.")"; wait_idle
  check "a timeout falls back to say" eq "$(said)" "Slow network."

  sarvam_env; run_hook "$(claude_payload s1 "$M No key.")"; wait_idle
  check "no key falls back to say" eq "$(said)" "No key."
  check "without a key nothing is sent" eq "$(cat "$FAKE/curl.args" 2>/dev/null)" ""

  sarvam_env; echo 'TTS_SARVAM_KEY_VAR=SHIVAM_SARVAM_API_KEY' >> "$HOME/.claude/tts-config"
  SHIVAM_SARVAM_API_KEY=k-mine run_hook "$(claude_payload s1 "$M Named variable.")"; wait_idle
  check "the key can come from a named variable" has "$(cat "$FAKE/curl.stdin")" "k-mine"

  sarvam_env; fake zsh 'echo "rc noise"; printf "\n__TTSKEY__k-shell\n"'
  run_hook "$(claude_payload s1 "$M From the login shell.")"; wait_idle
  check "the key is read from the login shell when not exported" has "$(cat "$FAKE/curl.stdin")" "k-shell"

  sarvam_env; export FAKE_SAY_SECS=4
  SARVAM_API_KEY=k run_hook "$(claude_payload s1 "$M Stop the audio.")"
  i=0; while [ ! -s "$FAKE/played.log" ] && [ $i -lt 60 ]; do sleep 0.1; i=$((i + 1)); done
  tts next >/dev/null; t0=$SECONDS; wait_idle
  check "tts next stops Sarvam audio too" eq "$(statuses)" "stopped"
  check "it stops at once" test $((SECONDS - t0)) -le 2
fi

# ---------------------------------------------------------------------------
if section "install"; then
  new_env; rm -rf "$HOME/.claude/hooks"
  bash "$SRC/install.sh" --no-build >/dev/null
  check "install copies the hook and the library" test -x "$(hooks)/speak-summary.sh" -a -f "$(hooks)/tts-lib.sh"
  check "doctor accepts a fresh install" has "$(tts doctor)" "installed files match the last install"
  for i in 1 2 3 4; do echo "# local edit $i" >> "$(hooks)/tts"; bash "$SRC/install.sh" --no-build >/dev/null; sleep 1.1; done
  check "only the newest two backups are kept" eq "$(ls "$(hooks)"/tts.bak.* | wc -l | tr -d ' ')" 2
  echo "# drift" >> "$(hooks)/tts-lib.sh"
  check "doctor notices a changed file" has "$(tts doctor)" "changed since install"
fi
