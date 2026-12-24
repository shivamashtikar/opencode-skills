// tts-panel: small always-on-top "now speaking" panel for Claude spoken summaries.
// Reads ~/.claude/tts-state/current.json (who is speaking, player pid) and
// ~/.claude/tts-state/queue/*.json (who is waiting). Buttons call ~/.claude/hooks/tts.
// Never takes focus. Hides when idle and quits after 15 s of nothing to show.
import AppKit
import Darwin

let home = FileManager.default.homeDirectoryForCurrentUser.path
let stateDir = home + "/.claude/tts-state"
let currentPath = stateDir + "/current.json"
let queueDir = stateDir + "/queue"
let muteFlag = home + "/.claude/tts-off"
let ttsCLI = home + "/.claude/hooks/tts"

struct Item {
    var title: String
    var project: String
    var excerpt: String
    var session: String
    var pid: Int32          // player (say) pid, or the worker pid for queue entries
    var enq: Double
    var workerPid: Int32 = 0
    var chunk: Int = 0
    var chunks: Int = 0
    var link: String = ""   // claude:// deep link that opens the thread (empty for terminal sessions)
}

func readJSON(_ path: String) -> [String: Any]? {
    guard let d = FileManager.default.contents(atPath: path),
          let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
    return o
}

func item(_ o: [String: Any], pidKey: String) -> Item {
    var it = Item(title: (o["title"] as? String) ?? "",
                  project: (o["project"] as? String) ?? "",
                  excerpt: (o["excerpt"] as? String) ?? "",
                  session: (o["session"] as? String) ?? "",
                  pid: Int32((o[pidKey] as? NSNumber)?.intValue ?? 0),
                  enq: (o["enqueuedAt"] as? NSNumber)?.doubleValue ?? 0)
    it.link = (o["link"] as? String) ?? ""
    return it
}

// Only ever open our own deep links, whatever a state file says.
func openThread(_ link: String) {
    guard link.hasPrefix("claude://code/"), let u = URL(string: link) else { return }
    NSWorkspace.shared.open(u)
}

// A label that opens a thread when clicked. Works on the first click even though the panel
// never becomes the active window.
final class LinkLabel: NSTextField {
    var link = ""
    override func mouseDown(with event: NSEvent) { openThread(link) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

func alive(_ pid: Int32) -> Bool { pid > 0 && kill(pid, 0) == 0 }

// True while the process is stopped (SIGSTOP), i.e. speech is paused.
func isStopped(_ pid: Int32) -> Bool {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return false }
    return info.kp_proc.p_stat == 4 // SSTOP
}

func runCLI(_ args: [String]) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/bash")
    p.arguments = [ttsCLI] + args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try? p.run()
}

let pausedFlag = stateDir + "/paused"

// The speaker is alive while its worker is: between chunks the player pid is briefly dead.
func readCurrent() -> Item? {
    guard let o = readJSON(currentPath) else { return nil }
    var it = item(o, pidKey: "pid")
    it.workerPid = Int32((o["workerPid"] as? NSNumber)?.intValue ?? 0)
    it.chunk = (o["chunk"] as? NSNumber)?.intValue ?? 0
    it.chunks = (o["chunks"] as? NSNumber)?.intValue ?? 0
    return alive(it.workerPid > 0 ? it.workerPid : it.pid) ? it : nil
}

func readQueue() -> [Item] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: queueDir)) ?? []
    var out: [Item] = []
    for n in names where n.hasSuffix(".json") {
        guard let o = readJSON(queueDir + "/" + n) else { continue }
        let it = item(o, pidKey: "workerPid")
        if alive(it.pid) { out.append(it) }
    }
    return out.sorted { $0.enq < $1.enq }
}

final class Act: NSObject {
    let f: () -> Void
    init(_ f: @escaping () -> Void) { self.f = f }
    @objc func fire() { f() }
}

final class HUD: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class Controller {
    let width: CGFloat = 348
    let panel: HUD
    let effect = NSVisualEffectView()
    var acts: [Act] = []
    var lastSig = ""
    var shown = false
    var idleSince: Date? = Date()
    var mutedUntil = Date.distantPast
    var wasMuted = FileManager.default.fileExists(atPath: muteFlag)

    init() {
        panel = HUD(contentRect: NSRect(x: 0, y: 0, width: width, height: 120),
                    styleMask: [.borderless, .nonactivatingPanel],
                    backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 14
        effect.layer?.masksToBounds = true
        panel.contentView = effect
    }

    func label(_ s: String, size: CGFloat, weight: NSFont.Weight = .regular,
               color: NSColor = .labelColor, lines: Int = 1, link: String = "") -> NSTextField {
        let t: NSTextField
        if link.hasPrefix("claude://") {
            let l = LinkLabel(wrappingLabelWithString: size >= 12 ? s + "  ↗" : s)
            l.link = link
            l.toolTip = "Open this thread in Claude"
            t = l
        } else {
            t = NSTextField(wrappingLabelWithString: s)
        }
        t.font = .systemFont(ofSize: size, weight: weight)
        t.textColor = color
        t.maximumNumberOfLines = lines
        t.lineBreakMode = lines > 1 ? .byWordWrapping : .byTruncatingTail
        t.cell?.truncatesLastVisibleLine = true
        t.preferredMaxLayoutWidth = width - 28
        return t
    }

    func button(_ title: String, _ symbol: String, _ f: @escaping () -> Void) -> NSButton {
        let a = Act(f)
        acts.append(a)
        let b = NSButton(title: title, target: a, action: #selector(Act.fire))
        b.bezelStyle = .rounded
        b.controlSize = .small
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
            b.image = img
            b.imagePosition = .imageLeading
        }
        return b
    }

    func hstack(_ views: [NSView]) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .horizontal
        s.spacing = 6
        s.alignment = .centerY
        return s
    }

    func render(cur: Item?, queue: [Item], paused: Bool, toastMuted: Bool) {
        effect.subviews.forEach { $0.removeFromSuperview() }
        acts.removeAll()

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: effect.topAnchor),
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            stack.widthAnchor.constraint(equalToConstant: width),
        ])

        if toastMuted {
            stack.addArrangedSubview(hstack([
                label("●", size: 11, color: .systemOrange),
                label("Spoken summaries are muted", size: 12, weight: .semibold),
            ]))
            stack.addArrangedSubview(button("Unmute", "speaker.wave.2.fill") { runCLI(["unmute"]) })
        } else {
            let waiting = queue.count
            var head: [NSView] = [
                label("●", size: 11, color: paused ? .systemOrange : .systemGreen),
                label(cur == nil ? "Up next" : (paused ? "Paused" : "Speaking")
                        + ((cur?.chunks ?? 0) > 1 ? " \(cur!.chunk)/\(cur!.chunks)" : ""),
                      size: 11, weight: .medium, color: .secondaryLabelColor),
            ]
            if waiting > 0 {
                head.append(label("· \(waiting) waiting", size: 11, color: .secondaryLabelColor))
            }
            stack.addArrangedSubview(hstack(head))

            if let c = cur {
                stack.addArrangedSubview(label(c.title.isEmpty ? c.project : c.title,
                                               size: 13, weight: .semibold, link: c.link))
                if !c.project.isEmpty && c.project != c.title {
                    stack.addArrangedSubview(label(c.project, size: 11, color: .tertiaryLabelColor,
                                                   link: c.link))
                }
                if !c.excerpt.isEmpty {
                    stack.addArrangedSubview(label(c.excerpt, size: 11,
                                                   color: .secondaryLabelColor, lines: 2))
                }
                var btns: [NSView] = [
                    button(paused ? "Resume" : "Pause", paused ? "play.fill" : "pause.fill") {
                        runCLI([paused ? "resume" : "pause"])
                    },
                    button("Stop", "stop.fill") { runCLI(["next"]) },
                    button("Mute", "speaker.slash.fill") { runCLI(["mute"]) },
                ]
                if waiting > 0 {
                    btns.append(button("Clear", "xmark") { runCLI(["clear"]) })
                }
                stack.addArrangedSubview(hstack(btns))
            }

            if waiting > 0 {
                let sep = NSBox()
                sep.boxType = .separator
                sep.translatesAutoresizingMaskIntoConstraints = false
                stack.addArrangedSubview(sep)
                sep.widthAnchor.constraint(equalToConstant: width - 28).isActive = true
                if cur != nil {
                    stack.addArrangedSubview(label("Up next", size: 10, weight: .medium,
                                                   color: .tertiaryLabelColor))
                }
                for q in queue.prefix(4) {
                    let name = q.title.isEmpty ? q.project : q.title
                    let l = label(name, size: 11, color: .labelColor, link: q.link)
                    l.setContentHuggingPriority(.defaultLow, for: .horizontal)
                    l.preferredMaxLayoutWidth = width - 28 - 70
                    let skip = button("Skip", "forward.end.fill") { runCLI(["skip", q.session]) }
                    stack.addArrangedSubview(hstack([l, skip]))
                }
                if waiting > 4 {
                    stack.addArrangedSubview(label("+ \(waiting - 4) more", size: 10,
                                                   color: .tertiaryLabelColor))
                }
            }
        }

        effect.layoutSubtreeIfNeeded()
        let h = max(stack.fittingSize.height, 60)
        let old = panel.frame
        // Bottom-right corner; the bottom edge stays put so the panel grows upward.
        var f = NSRect(x: old.origin.x, y: old.origin.y, width: width, height: h)
        if !shown, let scr = NSScreen.main {
            let v = scr.visibleFrame
            f.origin = NSPoint(x: v.maxX - width - 16, y: v.minY + 16)
        }
        panel.setFrame(f, display: true)

        // Debug aid: TTS_PANEL_SNAPSHOT=/path/x.png writes the panel's view to a PNG (no screen
        // recording permission needed).
        if let path = ProcessInfo.processInfo.environment["TTS_PANEL_SNAPSHOT"] {
            let b = effect.bounds
            if let rep = effect.bitmapImageRepForCachingDisplay(in: b) {
                effect.cacheDisplay(in: b, to: rep)
                let img = NSImage(size: b.size)
                img.lockFocus()
                NSColor(calibratedWhite: 0.16, alpha: 1).setFill()
                b.fill()
                rep.draw(in: b)
                img.unlockFocus()
                if let tiff = img.tiffRepresentation, let r = NSBitmapImageRep(data: tiff),
                   let png = r.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path))
                }
            }
        }
    }

    func show() {
        if !shown {
            shown = true
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.18; self.panel.animator().alphaValue = 1 }
        }
    }

    func hide() {
        if shown {
            shown = false
            panel.orderOut(nil)
            lastSig = ""
        }
    }

    func tick() {
        let cur = readCurrent()
        let queue = readQueue()
        let muted = FileManager.default.fileExists(atPath: muteFlag)
        if muted && !wasMuted { mutedUntil = Date().addingTimeInterval(6) }
        wasMuted = muted

        var sig = ""
        var toast = false
        if cur != nil || !queue.isEmpty {
            idleSince = nil
            let paused = FileManager.default.fileExists(atPath: pausedFlag)
                || (cur.map { alive($0.pid) && isStopped($0.pid) } ?? false)
            sig = "A|\(cur?.session ?? "")|\(cur?.chunk ?? 0)|\(cur?.excerpt ?? "")|\(paused)|"
                + queue.map { $0.session + $0.title }.joined(separator: ",")
            if sig != lastSig {
                render(cur: cur, queue: queue, paused: paused, toastMuted: false)
            }
            show()
        } else if muted && Date() < mutedUntil {
            idleSince = nil
            toast = true
            sig = "M"
            if sig != lastSig { render(cur: nil, queue: [], paused: false, toastMuted: true) }
            show()
        } else {
            hide()
            if idleSince == nil { idleSince = Date() }
            if Date().timeIntervalSince(idleSince!) > 15 { exit(0) }
            return
        }
        _ = toast
        lastSig = sig
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = Controller()
Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { _ in controller.tick() }
controller.tick()
app.run()
