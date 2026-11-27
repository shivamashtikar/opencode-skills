// Headless test for the tmux-notify TUI plugin: drives a mocked context.data.on
// bus and records CLI invocations via a wrapper script.
import assert from "node:assert"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"

const TMP = fs.mkdtempSync(path.join(os.tmpdir(), "tmux-plugin-test-"))
const CONFIG = path.join(TMP, "config")
const LOG = path.join(TMP, "calls.log")
const WRAPPER = path.join(TMP, "wrapper.py")

process.env.XDG_CONFIG_HOME = CONFIG // no config file -> defaults (all enabled)
process.env.TMUX_MCP_CLI = WRAPPER
process.env.TMUX_PANE = "%69"

fs.writeFileSync(WRAPPER, [
  "#!/usr/bin/env python3",
  "import json, sys",
  `open(${JSON.stringify(LOG)}, "a").write(json.dumps(sys.argv[1:]) + "\\n")`,
  "",
].join("\n"))

const plugin = (await import("../plugin/tui.js")).default
assert.equal(plugin.id, "tmux-notify.tui")

function mount(route = "ses_1", extra = {}) {
  const handlers = {}
  const context = {
    data: {
      on: (type, fn) => {
        handlers[type] = fn
        return () => delete handlers[type]
      },
      session: {
        get: () => ({ title: "Build things", directory: "/work/my-proj" }),
        root: (id) => (["ses_3", "ses_4", "ses_6"].includes(id) ? "ses_1" : id),
      },
    },
    ui: { router: { current: () => ({ type: "session", sessionID: route }) }, ...extra },
  }
  const cleanup = plugin.setup(context)
  return { emit: (type, data) => handlers[type]?.({ type, data }), cleanup, handlers }
}

const wait = (ms) => new Promise((r) => setTimeout(r, ms))
const readCalls = () =>
  fs.existsSync(LOG)
    ? fs.readFileSync(LOG, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l))
    : []
const arg = (call, flag) => (call.includes(flag) ? call[call.indexOf(flag) + 1] : null)

let failures = 0
function check(name, cond, extra = "") {
  console.log((cond ? "PASS " : "FAIL ") + name + (cond ? "" : " -- " + extra))
  if (!cond) failures++
}

const bus = mount("ses_1")
bus.emit("permission.asked", { id: "per_1", sessionID: "ses_1", action: "shell", resources: ["rm -rf /tmp/x"] })
bus.emit("permission.replied", { sessionID: "ses_1", requestID: "per_1", reply: "once" })
bus.emit("form.created", { form: { id: "frm_1", sessionID: "ses_1", title: "Pick one", description: "A or B?" } })
bus.emit("form.replied", { id: "frm_1", sessionID: "ses_1" })
bus.emit("session.execution.succeeded", { sessionID: "ses_3" })
bus.emit("session.execution.failed", { sessionID: "ses_4", error: { message: "boom" } })
bus.emit("session.execution.interrupted", { sessionID: "ses_6" })
await wait(1200)
const calls = readCalls()

const perm = calls.find((c) => c.includes("perm-per_1") && c[0] === "notify")
check("permission.asked fires sticky question on this TUI's pane", !!perm &&
  arg(perm, "--title") === "Approval needed" && arg(perm, "--severity") === "question" &&
  perm.includes("--sticky") && arg(perm, "--tmux-pane") === "%69", JSON.stringify(perm))
check("permission body has session, action and resource", !!perm &&
  arg(perm, "--body") === "Build things (my-proj)\naction: shell\nrm -rf /tmp/x", JSON.stringify(perm))
check("permission.replied dismisses by request id",
  calls.some((c) => c[0] === "dismiss" && c[1] === "perm-per_1"), JSON.stringify(calls))

const form = calls.find((c) => c[0] === "notify" && c.includes("form-frm_1"))
check("form.created fires sticky question", !!form && arg(form, "--title") === "Pick one" &&
  form.includes("--sticky") && arg(form, "--tmux-pane") === "%69" &&
  arg(form, "--body") === "Build things (my-proj)\nA or B?", JSON.stringify(form))
check("form.replied dismisses", calls.some((c) => c[0] === "dismiss" && c[1] === "form-frm_1"))

const turn = calls.find((c) => c.includes("turn-ses_3"))
check("turn done fires timed success", !!turn && arg(turn, "--severity") === "success" &&
  arg(turn, "--timeout-ms") === "5000" && arg(turn, "--body") === "Build things (my-proj)",
  JSON.stringify(turn))

const failed = calls.find((c) => c.includes("turn-ses_4"))
check("execution failed fires sticky error with message", !!failed &&
  arg(failed, "--title") === "Turn failed" && failed.includes("--sticky") &&
  arg(failed, "--body").includes("boom"), JSON.stringify(failed))

const interrupted = calls.find((c) => c.includes("turn-ses_6"))
check("interrupted fires sticky error", !!interrupted &&
  arg(interrupted, "--title") === "Turn interrupted" && interrupted.includes("--sticky"),
  JSON.stringify(interrupted))

// A TUI that is not showing the session must stay silent.
fs.rmSync(LOG, { force: true })
const other = mount("ses_other")
other.emit("permission.asked", { id: "per_9", sessionID: "ses_1", action: "shell", resources: [] })
other.emit("session.execution.succeeded", { sessionID: "ses_3" })
await wait(500)
check("non-owning TUI does not notify", readCalls().length === 0, JSON.stringify(readCalls()))
other.cleanup()

bus.cleanup()
check("cleanup unsubscribes", Object.keys(bus.handlers).length === 0)

// config gating
fs.mkdirSync(path.join(CONFIG, "tmux-mcp"), { recursive: true })
fs.writeFileSync(path.join(CONFIG, "tmux-mcp", "config.json"), JSON.stringify({
  auto: {
    permission_asked: { enabled: false },
    turn_done: { enabled: false },
    execution_failed: { enabled: false },
  },
}))
fs.rmSync(LOG, { force: true })
const gated = mount("ses_1")
gated.emit("permission.asked", { id: "per_2", sessionID: "ses_1", action: "shell", resources: [] })
gated.emit("permission.replied", { sessionID: "ses_1", requestID: "per_2" })
gated.emit("session.execution.succeeded", { sessionID: "ses_3" })
gated.emit("session.execution.failed", { sessionID: "ses_4" })
await wait(600)
gated.cleanup()
check("config disables all", readCalls().length === 0, JSON.stringify(readCalls()))

console.log()
console.log("FAILURES:", failures ? failures : "none")
process.exit(failures ? 1 : 0)
