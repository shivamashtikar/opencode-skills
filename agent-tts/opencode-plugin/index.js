// agent-tts — speak the "🔊 Spoken:" paragraph at the end of OpenCode replies.
//
// OpenCode has no shell-command hooks like Claude Code's settings.json Stop hook, so this
// plugin watches the equivalent event — session.execution.succeeded (fired when a turn's
// agent execution completes; session.idle never fires for this flow) — extracts the final
// assistant message, and feeds it to the agent-tts hook through the tts-relay app.
//
// The relay detour is not optional: the OpenCode server runs in launchd's Background
// domain, and every process it spawns inherits that domain, where `say` silently no-ops
// (rc=0, no audio) and the popup panel cannot show. `open` hands tts-relay.app to
// LaunchServices, which runs it in the user's GUI login session (Aqua), where speech
// works. Claude Code and Cursor run their hooks from the terminal and need no relay.
//
// The event reaches this plugin once per loaded location (the subscription is the
// server's whole event stream). Exactly one instance relays each reply: the first to
// create an exclusive lock file named after the reply message. The lock stays, so an
// instance that hears the event late still finds it.
//
// The marker rule itself needs no OpenCode setup: with no global
// ~/.config/opencode/AGENTS.md, OpenCode falls back to ~/.claude/CLAUDE.md, which already
// carries the "Spoken summaries" rule.
//
// Register in opencode.json:
//   "plugins": [{ "package": "./plugins/agent-tts", "options": { "voice": "Rishi", ... } }]
// Options (optional): { "voice": "Rishi", "rate": 180, "maxChars": 1500, "prefix": true }
// They ride in the payload (say_voice/say_rate/tts_max_chars/tts_prefix) because the
// relayed process does not inherit this server's environment.

import { spawn } from "node:child_process";
import { createHash } from "node:crypto";
import {
  closeSync,
  existsSync,
  openSync,
  readdirSync,
  statSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const HOOKDIR = join(process.env.HOME, ".claude", "hooks");
const RELAY = join(HOOKDIR, "tts-relay.app");
const MARKER = "🔊";
const LOCK_KEEP_MS = 24 * 60 * 60 * 1000;

// Plugin/client responses wrap their payload in {data}; accept either shape.
const unwrap = (r) => (r && typeof r === "object" && "data" in r ? r.data : r);

export default {
  id: "agent-tts",
  async setup(ctx) {
    if (!existsSync(RELAY)) {
      console.error(`[agent-tts] ${RELAY} not found; run agent-tts/install.sh first`);
      return;
    }

    const opts = ctx.options ?? {};
    const tune = {};
    if (opts.voice) tune.say_voice = String(opts.voice);
    if (opts.rate) tune.say_rate = String(opts.rate);
    if (opts.maxChars) tune.tts_max_chars = String(opts.maxChars);
    if (opts.prefix === false) tune.tts_prefix = "0";

    const log = (message) => console.error(`[agent-tts] ${message}`);

    // O_EXCL create: true for one instance only. Returns null if the reply is already claimed.
    const claim = (sessionID, messageID) => {
      const lock = join(tmpdir(), `agent-tts-${sessionID}-${messageID}.lock`);
      try {
        closeSync(openSync(lock, "wx"));
        return lock;
      } catch {
        return null;
      }
    };

    // Claims are never released, so drop day-old ones here.
    try {
      for (const name of readdirSync(tmpdir())) {
        if (!/^agent-tts-.*\.lock$/.test(name)) continue;
        const path = join(tmpdir(), name);
        try {
          if (Date.now() - statSync(path).mtimeMs > LOCK_KEEP_MS) unlinkSync(path);
        } catch {}
      }
    } catch {}

    // Turn-end speech for one session. `open` returns at once and LaunchServices runs
    // the relay in the GUI session, so this never blocks event dispatch or the server.
    const speak = async (sessionID) => {
      try {
        const session = unwrap(await ctx.session.get({ sessionID }));
        if (!session) return;
        // Subagent sessions (explore, plan) speak through their parent; skip them.
        if (session.parentID) return;

        const messages = unwrap(await ctx.session.context({ sessionID }));
        if (!Array.isArray(messages)) return;

        // The final reply is the last assistant message's text parts.
        for (let i = messages.length - 1; i >= 0; i--) {
          const m = messages[i];
          if (m?.type !== "assistant") continue;
          const text = (m.content ?? [])
            .filter((p) => p?.type === "text")
            .map((p) => p.text)
            .join("\n");
          if (!text.includes(MARKER)) return;

          const lock = claim(sessionID, m.id ?? createHash("sha1").update(text).digest("hex"));
          if (!lock) return;

          const payload = JSON.stringify({
            app: "opencode",
            session_id: sessionID,
            cwd: session.location?.directory ?? ctx.location.directory,
            title: session.title ?? "",
            last_assistant_message: text,
            ...tune,
          });
          const file = join(tmpdir(), `agent-tts-payload-${sessionID}-${Date.now()}.json`);
          writeFileSync(file, payload);
          const child = spawn("open", ["-n", RELAY, "--args", file], {
            stdio: "ignore",
            detached: true,
          });
          child.on("error", (e) => {
            log(`open failed: ${(e && e.message) || e}`);
            for (const path of [file, lock]) {
              try {
                unlinkSync(path);
              } catch {}
            }
          });
          child.unref();
          return;
        }
      } catch (e) {
        log((e && e.message) || e);
      }
    };

    const controller = new AbortController();
    void (async () => {
      try {
        for await (const event of ctx.event.subscribe({
          types: ["session.execution.succeeded"],
          signal: controller.signal,
        })) {
          const sessionID = event?.data?.sessionID;
          if (sessionID) void speak(sessionID);
        }
      } catch {}
    })();

    return () => controller.abort();
  },
};
