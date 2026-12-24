# agent-tts

Hear the gist of an agent's reply while you are away from the screen. When a reply ends with a
`🔊 **Spoken:**` paragraph, a hook reads it aloud with macOS `say`, and a small popup lets you
pause, stop or mute it. Replies without the marker stay silent.

Works with Claude Code, Cursor and Grok Build. macOS only.

## What it does

- Speaks only the paragraph after the last `🔊 Spoken:` marker, prefixed with the project name.
- Splits long text into short sentence chunks, one `say` call each (long single calls can stall).
- Queues replies from parallel sessions, first come first served. A newer reply from the same
  session replaces its older one.
- Shows a popup at the bottom right: thread title, current chunk, Pause / Stop / Mute, and the
  waiting queue with Skip and Clear. It never takes focus and quits when idle.
- For Claude desktop threads, clicking the title opens that thread (`claude://code/` deep link).

## Requirements

`say` (built in), `jq`, `perl`, and the Xcode command line tools (`swiftc`) for the popup and the
sentence splitter. Without `swiftc`, speech still works with a simpler splitter and no popup.

## Install

```bash
./install.sh --copy   # default: copies the files into ~/.claude/hooks
./install.sh --link   # symlinks to this checkout: edits here apply immediately
```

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

### 2. Tell the agent to write the marker

Add this to `~/.claude/CLAUDE.md` (or your agent's global rules):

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
| `tts mute` / `tts unmute` | Silence everything (on a call) until unmuted |

## Settings

Environment variables read by the hook:

| Variable | Default | Meaning |
|---|---|---|
| `SAY_VOICE` | system voice | Voice for `say`, for example `Rishi` |
| `SAY_RATE` | system rate | Words per minute |
| `TTS_MAX_CHARS` | `1500` | Longest summary spoken |
| `TTS_CHUNK_CHARS` | `180` | Target size of one chunk |
| `TTS_PREFIX` | `1` | `0` drops the "In <project>." prefix |

## Files

| File | Role |
|---|---|
| `speak-summary.sh` | The hook: extracts the marker paragraph, chunks, queues and speaks |
| `tts` | Command line controls, also used by the popup buttons |
| `tts-panel/main.swift` | The popup |
| `tts-split/main.swift` | Sentence splitter (Apple `NLTokenizer`, handles mixed Hindi and English) |

The hook detaches a worker and exits, so the agent is never blocked. State lives in
`~/.claude/tts-state/`: `current.json` (who is speaking) and `queue/` (one file per waiting reply).

The apps send different payloads. Claude Code and Grok Build include the reply text in `Stop`.
Cursor includes it in `afterAgentResponse`; its `stop` only points at a transcript file, if any.

## Troubleshooting

- **Nothing is spoken:** check the reply has the marker, and run `tts status` to see if it is muted.
- **A new app behaves oddly:** `touch ~/.claude/tts-debug`, trigger a reply, then read
  `~/.claude/tts-state/last-input.<App>.json`. It holds the raw hook input, including reply text and, from Cursor, your email address.
  Delete `~/.claude/tts-debug` to stop capturing.
- **Popup layout:** run the panel with `TTS_PANEL_SNAPSHOT=/path/panel.png` to save its view.

## Status

Claude Code and local Cursor chats (Agent Host runtime) have spoken replies in the real apps. The
Grok Build path is tested with sample payloads only.
