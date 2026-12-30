# agent-tts

Hear the gist of an agent's reply while you are away from the screen. When a reply ends with a
`🔊 **Spoken:**` paragraph, a hook reads it aloud with macOS `say`, and a small popup lets you
pause, stop or mute it. Replies without the marker stay silent.

Works with Claude Code, Cursor, Grok Build, OpenCode and Sarvam Code. macOS only.

## What it does

- Speaks only the paragraph after the last `🔊 Spoken:` marker that starts a line, prefixed with the
  project name. Markers quoted mid-sentence or inside code blocks are ignored.
- Splits long text into short sentence chunks, one `say` call each (long single calls can stall).
- Queues replies from parallel sessions, first come first served. A newer reply from the same
  session replaces its older one.
- Shows a popup at the bottom right: thread title, current chunk, Pause / Stop / Mute, and the
  waiting queue with Skip and Clear. It never takes focus and quits when idle.
- For Claude desktop threads, clicking the title opens that thread (`claude://code/` deep link).
- Stays quiet while you are on a call or your screen is locked, then offers what you missed.
- Keeps recent summaries, so you can replay one you did not catch.
- Can use a Sarvam voice instead of `say` (opt-in).

## Requirements

`say` (built in), `jq`, `perl`, and the Xcode command line tools (`swiftc`) for the popup and the
sentence splitter. Without `swiftc`, speech still works with a simpler splitter and no popup.

## Install

```bash
./install.sh --copy   # default: copies the files into ~/.claude/hooks
./install.sh --link   # symlinks to this checkout: edits here apply immediately
```

This also installs the OpenCode server plugin into `~/.config/opencode/plugins/agent-tts`
and the `tts-relay.app` launcher into `~/.claude/hooks/` (see [OpenCode setup](#opencode-setup)).
Sarvam Code uses the same hook script; register it in `$SARVAM_HOME/config.toml` (see
[Sarvam Code setup](#sarvam-code-setup)).

Other options: `--no-build` and `--dry-run`. A differing file already in place is kept as
`<name>.bak.<timestamp>`. Compiled binaries are built next to the installed sources.

The installer does not touch any settings file. Do the two steps below yourself.

### 1. Register the hook

**Claude Code** (`~/.claude/settings.json`). Add to your existing `hooks`; keep other entries:

```json
{
  "hooks": {
    "Stop": [
      {
        "hooks": [
          { "type": "command", "command": "bash ~/.claude/hooks/speak-summary.sh", "async": true }
        ]
      }
    ]
  }
}
```

**Grok Build terminal UI** (`grok`) needs nothing extra: it reads the Claude settings. It runs
these hooks only in trusted folders (`/hooks-trust`) and ignores `async`, which is fine because the
hook returns at once.

**Cursor** needs its own entry in `~/.cursor/hooks.json`. See [Cursor setup](#cursor-setup).

**OpenCode** has no shell-command hooks; it uses a server plugin instead. See
[OpenCode setup](#opencode-setup).

**Sarvam Code** registers the same script as a `Stop` hook in `$SARVAM_HOME/config.toml`
(default `~/.sarvam/config.toml`). See [Sarvam Code setup](#sarvam-code-setup).

### 2. Tell the agent to write the marker

Add this to `~/.claude/CLAUDE.md` (or your agent's global rules). For Sarvam Code, put it in
`developer_instructions` in `$SARVAM_HOME/config.toml` (or a project `AGENTS.md`); see
[Sarvam Code setup](#sarvam-code-setup).

```markdown
# Spoken summaries

A Stop hook reads the last paragraph of my reply aloud when it starts with the marker `🔊 **Spoken:**`.
I read replies by ear while away from the screen.

- When a reply is long or explanatory (roughly more than a short paragraph: explanations, findings,
  plans, status reports, decisions), end it with a final paragraph starting `🔊 **Spoken:**` and
  nothing after it. Short replies get no marker and stay silent.
- Write it for the ear, about 60-120 words, plain prose, in this order: what this is about, the one
  thing that matters, then what happens next and who owns it. When I need to decide something, give
  the options in a word or two each, the trade-off, and the recommendation.
- No code, file paths, URLs, tables, markdown or bullet lists in it. Say numbers as words ("two tests
  failed", not "2/14"). It must stand alone, without the text above it.
- If the reply ends with a question or an approval request, say that clearly in the spoken paragraph.
```

## Cursor setup

This covers the Cursor app. Cursor's own documentation now calls its agent "Grok Build"; it is a
different program from the `grok` terminal UI above.

### 1. Register the hook

Add it to `afterAgentResponse` in `~/.cursor/hooks.json`, keeping any entries you already have:

```json
{
  "version": 1,
  "hooks": {
    "afterAgentResponse": [
      { "command": "/Users/YOU/.claude/hooks/speak-summary.sh", "timeout": 10 }
    ]
  }
}
```

Use an absolute path, and check the script is executable (`chmod +x`), because Cursor runs it
directly. Do not add a `stop` entry.

Why this event: it passes the reply text itself. `stop` only passes `transcript_path`, which is
`null` in Cursor's newer Agent Host runtime, so a `stop` hook there has nothing to read. That
includes the Claude `Stop` hook that Cursor imports from `~/.claude/settings.json` (**Settings →
Agents → Third-Party Imports**). Where the imported hook does get a transcript, the script uses the
generation id to speak each reply once.

User-level hooks do not run in Cursor cloud agents.

### 2. Add the marker rule to Cursor

Without the marker in a reply, nothing is spoken. Open **Customize → Rules** and add the
"Spoken summaries" text above to your **User Rules**, then start a new chat. For a single project,
put the text in that project's `AGENTS.md` instead.

A rule file in `~/.cursor/rules/` does not work as a global rule: a chat in a folder under home did
not receive it (Cursor 3.35, Agent Host runtime).

### 3. Check that it runs

1. Send Cursor's agent a prompt that gets a long answer, and check the reply ends with the marker.
2. If it stays silent, first check the chat runs on your computer. A cloud agent runs elsewhere and
   never calls your local hooks. Then `touch ~/.claude/tts-debug`, send another prompt, and look in
   `~/.claude/tts-state/`. `last-input.Cursor-response.json` means `afterAgentResponse` ran; it
   should hold `text` and `conversation_id`. If only `last-input.Cursor.json` (from `stop`) appears,
   check the entry in `~/.cursor/hooks.json` and restart Cursor.

The panel title reads `Cursor · <project>`, and clicking it does nothing (the thread link is for
Claude desktop only).

References: [hooks](https://cursor.com/docs/hooks),
[third-party hooks](https://cursor.com/docs/reference/third-party-hooks),
[rules](https://cursor.com/docs/rules).

## OpenCode setup

OpenCode (V2) has no shell-command hooks like Claude's `Stop`. The server plugin installed
into `~/.config/opencode/plugins/agent-tts/` watches the equivalent event —
`session.execution.succeeded`, fired when a turn's agent execution completes — extracts the
final assistant message, and hands it to the same hook.

### 1. Register the plugin

In `~/.config/opencode/opencode.json`, keep any entries you already have:

```json
{
  "plugins": [{ "package": "./plugins/agent-tts" }]
}
```

The config reloads live; `opencode api get /api/plugin` should list `agent-tts` as active.

### 2. Why the relay app

The plugin cannot run `say` directly: the OpenCode server runs in launchd's **Background**
domain, and every process it spawns inherits that domain, where `say` silently no-ops
(exit 0, no audio — it even "synthesizes" empty files). So the plugin writes the payload to
a temp file and launches `~/.claude/hooks/tts-relay.app` with `open`. LaunchServices runs
the relay in the **Aqua** (GUI login) session, where it pipes the payload into
`speak-summary.sh`. This is also why the popup panel works there. The hook uses the same
relay as a fallback whenever any agent runs in the Background domain.

### 3. Marker rule

Nothing to do: with no global `~/.config/opencode/AGENTS.md`, OpenCode falls back to
`~/.claude/CLAUDE.md`, which already carries the "Spoken summaries" rule from step 2 of
the install. (If you later add a global OpenCode instructions file, copy the rule into it.)

### 4. Options

The relayed process does not inherit the server's environment, so plugin options ride in
the payload instead of env vars. In `opencode.json`:

```json
{
  "plugins": [
    {
      "package": "./plugins/agent-tts",
      "options": { "voice": "Rishi", "rate": 180, "maxChars": 1500, "prefix": true }
    }
  ]
}
```

All fields optional; defaults come from the hook's environment. An environment value set at
speak time still wins.

The panel title reads `OpenCode · <session title>`. Subagent sessions are skipped (they
speak through their parent), and one reply queues exactly one summary even with several
project locations loaded: instances settle it with a lock file per reply message.

## Sarvam Code setup

Sarvam Code has a `Stop` hook like Claude Code's. Its payload carries the reply text
(`last_assistant_message`), `session_id`, `cwd`, `transcript_path` and a `turn_id` extension.
The hook detects the launchd domain: in a terminal (Aqua) it calls `say` directly; in the
Background domain (for example when Sarvam Code is launched by a service or the desktop app)
it hands the payload to `tts-relay.app`, which runs in the Aqua login session. The relay is
installed by `install.sh`.

### 1. Register the hook

Add to `$SARVAM_HOME/config.toml` (default `~/.sarvam/config.toml`), keeping any entries you
already have:

```toml
[hooks]
[[hooks.Stop]]
[[hooks.Stop.hooks]]
type = "command"
command = "bash ~/.claude/hooks/speak-summary.sh"
```

Do not set `async = true`: Sarvam Code skips async hooks for now. The script detaches its
worker and exits at once, so the turn is not blocked either way.

Restart the session. `/hooks` in the TUI lists the hook; trust it there before it runs (a new
hook starts untrusted).

### 2. Add the marker rule

Sarvam Code does not read `~/.claude/CLAUDE.md`. Put the "Spoken summaries" text from step 2
of the install into `developer_instructions` in `$SARVAM_HOME/config.toml` (a root-level key,
before the first table), or into a project's `AGENTS.md`:

```toml
developer_instructions = """
# Spoken summaries

A Stop hook reads the last paragraph of my reply aloud when it starts with the marker `🔊 **Spoken:**`.
I read replies by ear while away from the screen.

- When a reply is long or explanatory (roughly more than a short paragraph: explanations, findings,
  plans, status reports, decisions), end it with a final paragraph starting `🔊 **Spoken:**` and
  nothing after it. Short replies get no marker and stay silent.
- Write it for the ear, about 60-120 words, plain prose, in this order: what this is about, the one
  thing that matters, then what happens next and who owns it. When I need to decide something, give
  the options in a word or two each, the trade-off, and the recommendation.
- No code, file paths, URLs, tables, markdown or bullet lists in it. Say numbers as words ("two tests
  failed", not "2/14"). It must stand alone, without the text above it.
- If the reply ends with a question or an approval request, say that clearly in the spoken paragraph.
"""
```

### 3. Check that it runs

1. Send a prompt that gets a long answer and check the reply ends with the marker.
2. If it stays silent, `touch ~/.claude/tts-debug`, send another prompt, and look for
   `~/.claude/tts-state/last-input.Sarvam Code.json`. It holds the raw hook input, including
   `last_assistant_message` and `turn_id`.

The panel title reads `Sarvam Code · <project>`, and clicking it does nothing (the thread link
is for Claude desktop only). The hook inherits your shell environment, so the settings below
work as usual.

## Calls and locked screen

Speech is held, not spoken:

- while the microphone is in use (a call or dictation), detected from `pmset -g assertions`;
- while the screen is locked;
- while muted.

A call or lock that starts mid-summary stops it. Held summaries are marked **missed**. Once you are
free, the popup shows how many, with **Play** and **Dismiss**. Nothing plays by itself. Play says the
newest one from each thread.

Set `TTS_HOLD=call` to ignore the screen lock, or `TTS_HOLD=off` to never hold.

## Controls

The popup has buttons. The same actions from a terminal:

```bash
~/.claude/hooks/tts status
```

| Command | Effect |
|---|---|
| `tts pause` / `tts resume` | Freeze and continue mid-sentence |
| `tts next` | Stop the current summary; the next queued one starts |
| `tts skip <session>` | Drop one queued summary |
| `tts clear` | Drop the queue, keep speaking the current one |
| `tts stop` | Stop now and clear the queue |
| `tts mute` / `tts unmute` | Silence everything until unmuted |
| `tts replay` / `tts replay 3` | Say the last summary again, or number 3 from the history |
| `tts replay missed` | Say what you missed |
| `tts dismiss` | Forget the missed ones |
| `tts history` | Recent summaries and what happened to each |
| `tts doctor` | Check tools, install and each app's hook |
| `tts test` | Speak a short sentence through the whole path |
| `tts log` | Why recent replies were or were not spoken |

History lives in `~/.claude/tts-state/history/`, readable only by you: the last 50 summaries, at
most 7 days old. The log keeps 500 lines and no reply text.

## Settings

Put `KEY=value` lines in `~/.claude/tts-config`, one per line, without trailing comments. This works
for every app. An environment variable of the same name wins. The file is read, never executed.

| Key | Default | Meaning |
|---|---|---|
| `SAY_VOICE` | system voice | Voice for `say`, for example `Rishi` |
| `SAY_RATE` | system rate | Words per minute |
| `TTS_MAX_CHARS` | `1500` | Longest summary spoken |
| `TTS_CHUNK_CHARS` | `180` | Target size of one chunk |
| `TTS_PREFIX` | `1` | `0` drops the "In <project>." prefix |
| `TTS_HOLD` | `call,locked` | When to hold speech; `off` to never hold |
| `TTS_ENGINE` | `say` | `sarvam` for the Sarvam voice |
| `TTS_SARVAM_KEY_VAR` | `SARVAM_API_KEY` | Name of the environment variable that holds your key |
| `TTS_SARVAM_SPEAKER` | `shubh_enhi_ads` | Any speaker of the chosen model |
| `TTS_SARVAM_MODEL` | `bulbul:v4-flash` | Text-to-speech model |
| `TTS_SARVAM_PACE` | `1` | 0.5 to 2.0 |

## Sarvam voice

Opt-in, because **each summary's text is sent to Sarvam's API**, and calls use your quota.

```
TTS_ENGINE=sarvam
TTS_SARVAM_KEY_VAR=SARVAM_API_KEY
```

The key stays in your environment; nothing writes it to disk. Apps opened from the Dock do not see
shell exports, so when the variable is empty the hook asks your login shell for it. Text with
Devanagari is sent as `hi-IN`, the rest as `en-IN`. If there is no key, the API returns an error or
a request takes over 8 seconds, the rest of that summary uses `say` and `tts log` says why.

API: [text to speech](https://docs.sarvam.ai/api/api-guides-tutorials/text-to-speech/overview).

## Files

| File | Role |
|---|---|
| `speak-summary.sh` | The hook: extracts the marker paragraph, chunks, queues and speaks |
| `tts-lib.sh` | Shared by the hook and `tts`: settings, history, log, hold checks, Sarvam requests |
| `tts` | Command line controls, also used by the popup buttons |
| `tests/` | `./tests/run.sh`: silent tests with a temporary home and fake audio |
| `tts-panel/main.swift` | The popup |
| `tts-split/main.swift` | Sentence splitter (Apple `NLTokenizer`, handles mixed Hindi and English) |
| `opencode-plugin/index.js` | OpenCode server plugin: watches turn completion, feeds the hook |
| `tts-relay.app` | One-file `.app` bundle launched via `open` by the OpenCode plugin and the hook's Background-domain fallback so speech runs in the GUI session |

The hook detaches a worker and exits, so the agent is never blocked. State lives in
`~/.claude/tts-state/`: `current.json` (who is speaking), `queue/` (one file per waiting reply),
`history/` and `log`.

The apps send different payloads. Claude Code and Grok Build include the reply text in `Stop`.
Cursor includes it in `afterAgentResponse`; its `stop` only points at a transcript file, if any.
Sarvam Code's `Stop` hook includes the reply text in `last_assistant_message` and adds a
`turn_id` extension, which the script uses to label the panel `Sarvam Code · <project>`.
OpenCode's plugin builds its own payload (`"app":"opencode"`, session id, working directory,
session title, reply text, plus any voice/rate options) and pipes it through the relay.

## Troubleshooting

- **Nothing is spoken:** run `tts log` to see why (no marker, muted, on a call, screen locked), then
  `tts doctor`, which checks each app's hook.
- **Held although you are not on a call:** some app is holding the microphone. `pmset -g assertions`
  shows it. `TTS_HOLD=locked` turns call detection off.
- **A new app behaves oddly:** `touch ~/.claude/tts-debug`, trigger a reply, then read
  `~/.claude/tts-state/last-input.<App>.json`. It holds the raw hook input, including reply text and, from Cursor, your email address.
  Delete `~/.claude/tts-debug` to stop capturing.
- **Popup layout:** run the panel with `TTS_PANEL_SNAPSHOT=/path/panel.png` to save its view.

## Status

Claude Code and local Cursor chats (Agent Host runtime) have spoken replies in the real apps. The
Grok Build path is tested with sample payloads only. OpenCode speaks verified end to end in the
running app (server v2.6.7): a turn ending with the marker queues one summary and says it in
full. Sarvam Code is verified end to end in the CLI (v0.68.1), including the Background-domain
relay path: a turn ending with the marker fires the Stop hook and speaks the summary in the
Aqua session.

History, replay, holding, `doctor` and the Sarvam voice pass the tests in `tests/` with faked audio,
microphone and network.
