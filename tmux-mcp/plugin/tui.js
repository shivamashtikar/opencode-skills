// tmux-notify — OpenCode V2 *TUI* plugin.
// Runs inside each TUI process, so process.env.TMUX_PANE is the pane the user
// is actually in (a server-side plugin only sees the shared service's pane).
//   permission.asked          → sticky question popup with a Jump button
//   permission.replied        → dismiss that popup
//   session.execution.*       → turn-done / error popups
// Gated by the "auto" section of ~/.config/tmux-mcp/config.json.
import { spawn } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"

const CONFIG_HOME = process.env.XDG_CONFIG_HOME || path.join(os.homedir(), ".config")
const CONFIG_DIR = path.join(CONFIG_HOME, "tmux-mcp")
const CONFIG_PATH = path.join(CONFIG_DIR, "config.json")

function cliPath() {
  if (process.env.TMUX_MCP_CLI) return process.env.TMUX_MCP_CLI
  try {
    const p = fs.readFileSync(path.join(CONFIG_DIR, "cli-path"), "utf8").trim()
    if (p) return p
  } catch {}
  return path.join(os.homedir(), "workspace", "opencode-skills", "tmux-mcp", "tmux_mcp", "notify_cli.py")
}

function autoConfig() {
  try {
    return (JSON.parse(fs.readFileSync(CONFIG_PATH, "utf8")) || {}).auto || {}
  } catch {
    return {}
  }
}

function fire(args) {
  const child = spawn("python3", [cliPath(), ...args], { stdio: "ignore", detached: true })
  child.on("error", () => {})
  child.unref()
}

function sessionInfo(context, sessionID) {
  let session
  try {
    session = sessionID ? context.data.session.get(sessionID) : undefined
  } catch {}
  return {
    title: session?.title || "",
    dir: session?.directory ? path.basename(session.directory) : "",
  }
}

// Every TUI receives every session's events; only the TUI showing the session
// (its current route; tab lists are shared across TUIs) should notify, or each one would fire
// with its own pane and the last writer would win.
function owns(context, sessionID) {
  if (!sessionID) return false
  try {
    const root = (id) => {
      try { return context.data.session.root(id) || id } catch { return id }
    }
    const target = root(sessionID)
    const route = context.ui.router.current()
    return route?.type === "session" && root(route.sessionID) === target
  } catch {
    return false
  }
}

function paneArgs() {
  return process.env.TMUX_PANE ? ["--tmux-pane", process.env.TMUX_PANE] : []
}

export default {
  id: "tmux-notify.tui",
  setup(context) {
    const on = (type, handler) =>
      context.data.on(type, (event) => {
        try {
          const data = event?.data ?? {}
          if (!/\.(replied|cancelled)$/.test(type) && !owns(context, data.sessionID ?? data.form?.sessionID)) return
          handler(data)
        } catch {}
      })

    const dispose = [
      on("permission.asked", (data) => {
        const cfg = autoConfig().permission_asked || {}
        if (cfg.enabled === false) return
        const info = sessionInfo(context, data.sessionID)
        const resources = Array.isArray(data.resources) ? data.resources : []
        const body = [
          [info.title, info.dir && "(" + info.dir + ")"].filter(Boolean).join(" "),
          "action: " + (data.action || "unknown"),
          data.message || "",
          ...resources.slice(0, 5),
        ].filter(Boolean).join("\n")
        const args = [
          "notify", "--title", "Approval needed", "--body", body,
          "--severity", "question", "--id", "perm-" + data.id,
          "--action-label", "Jump to prompt", ...paneArgs(),
        ]
        if (cfg.sticky !== false) args.push("--sticky")
        else args.push("--timeout-ms", String(cfg.timeout_ms ?? 0))
        fire(args)
      }),

      on("permission.replied", (data) => {
        const cfg = autoConfig().permission_asked || {}
        if (cfg.enabled === false || !data.requestID) return
        fire(["dismiss", "perm-" + data.requestID])
      }),

      // The agent's `question` tool: needs the user's input.
      on("form.created", (data) => {
        const cfg = autoConfig().permission_asked || {}
        if (cfg.enabled === false) return
        const form = data.form || {}
        const info = sessionInfo(context, form.sessionID)
        const body = [
          [info.title, info.dir && "(" + info.dir + ")"].filter(Boolean).join(" "),
          form.description || "",
        ].filter(Boolean).join("\n")
        const args = [
          "notify", "--title", form.title || "Input needed", "--body", body,
          "--severity", "question", "--id", "form-" + form.id,
          "--action-label", "Jump to question", "--sticky", ...paneArgs(),
        ]
        fire(args)
      }),

      on("form.replied", (data) => data.id && fire(["dismiss", "form-" + data.id])),
      on("form.cancelled", (data) => data.id && fire(["dismiss", "form-" + data.id])),

      on("session.execution.succeeded", (data) => {
        const cfg = autoConfig().turn_done || {}
        if (cfg.enabled === false) return
        const info = sessionInfo(context, data.sessionID)
        const args = [
          "notify", "--title", "Turn finished",
          "--body", [info.title || data.sessionID, info.dir && "(" + info.dir + ")"].filter(Boolean).join(" "),
          "--severity", "success", "--id", "turn-" + data.sessionID,
          "--action-label", "Jump to session", ...paneArgs(),
        ]
        if (cfg.timeout_ms != null) args.push("--timeout-ms", String(cfg.timeout_ms))
        else if (cfg.sticky === true) args.push("--sticky")
        else args.push("--timeout-ms", "5000")
        fire(args)
      }),

      ...["session.execution.failed", "session.execution.interrupted"].map((type) =>
        on(type, (data) => {
          const cfg = autoConfig().execution_failed || {}
          if (cfg.enabled === false) return
          const info = sessionInfo(context, data.sessionID)
          const failed = type.endsWith("failed")
          const body = [
            info.title || data.sessionID,
            failed ? data.error?.message : "",
          ].filter(Boolean).join("\n")
          fire([
            "notify", "--title", failed ? "Turn failed" : "Turn interrupted", "--body", body,
            "--severity", "error", "--id", "turn-" + data.sessionID,
            "--action-label", "Jump to session", "--sticky", ...paneArgs(),
          ])
        }),
      ),
    ]

    return () => dispose.reverse().forEach((cleanup) => cleanup?.())
  },
}
