// Tally: shows which Claude Code sessions need you. Status only: it can't answer or approve anything,
// and it has no network code. hook.js writes the event files this app reads.
import Cocoa
import SwiftUI

let env = ProcessInfo.processInfo.environment
let testing = env["TALLY_DIR"] != nil  // test copy: own folder, silent, writes what it shows to view.json
let eventDir: URL = {
    if let d = env["TALLY_DIR"] { return URL(fileURLWithPath: d) }
    var buf = [CChar](repeating: 0, count: 1024)
    confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count)
    return URL(fileURLWithPath: String(cString: buf)).appendingPathComponent("tally")
}()

// MARK: - Sessions

enum Mood: Int { case needsYou, done, working }  // also the order in the list

struct Pending { let call: String; let tool: String; let at: Double }

struct Session: Identifiable {
    let id: String
    var title = ""
    var renamed = false
    var mood = Mood.working
    var visible = false  // true once you've used it, so idle background sessions stay hidden
    var ended = false
    var pending: [Pending] = []
    var lastActive = 0.0  // last prompt or tool start
    var lastEvent = 0.0
    var project = "", transcript = "", via = "", app = ""
    var pid: pid_t = 0
    let tint: Int

    var name: String { title.isEmpty ? (project as NSString).lastPathComponent : title }
    var status: String {
        switch mood {
        case .needsYou: return "Needs your answer"
        case .done: return "Done, waiting for you"
        case .working: return "Working"
        }
    }

    mutating func settle() { pending = []; if mood == .needsYou { mood = .working } }

    mutating func apply(_ e: [String: Any]) {
        let at = e["at"] as? Double ?? 0
        lastEvent = at
        if let p = e["project"] as? String { project = p }
        if let t = e["transcript"] as? String, !t.isEmpty { transcript = t }
        if let v = e["via"] as? String { via = v }
        if let a = e["app"] as? String { app = a }
        if let p = e["pid"] as? Int, p > 0 { pid = pid_t(p) }
        switch e["kind"] as? String {
        case "prompt":
            visible = true; lastActive = at; pending = []; mood = .working
        case "pre":
            visible = true; lastActive = at
            if pending.isEmpty { mood = .working }
        case "ask":
            visible = true
            pending.append(Pending(call: e["call"] as? String ?? "", tool: e["tool"] as? String ?? "", at: at))
            mood = .needsYou
        case "post":
            if let i = pending.firstIndex(where: { $0.call == e["call"] as? String }) { pending.remove(at: i) }
            if pending.isEmpty && mood == .needsYou { mood = .working }
        case "note":
            if ["permission_prompt", "elicitation_dialog", "agent_needs_input"].contains(e["note"] as? String ?? "") { mood = .needsYou }
        case "stop":
            pending = []; mood = .done
        case "end":
            ended = true
        default: break
        }
    }

    /// Chat file lines: the session's title, and Esc (which has no hook of its own).
    mutating func read(_ row: [String: Any]) {
        switch row["type"] as? String {
        case "ai-title": if !renamed, let t = row["aiTitle"] as? String { title = t }
        case "custom-title": if let t = row["customTitle"] as? String, !t.isEmpty { title = t; renamed = true }
        case "user":
            guard let content = (row["message"] as? [String: Any])?["content"] else { return }
            let texts = (content as? String).map { [$0] } ?? (content as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
            guard texts.contains(where: { $0.hasPrefix("[Request interrupted by user") }),
                  let stamp = row["timestamp"] as? String, let when = isoDate.date(from: stamp),
                  when.timeIntervalSince1970 > lastActive else { return }
            pending = []; mood = .done
        default: break
        }
    }
}

let isoDate: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()

/// Reads the new complete lines of a growing file.
struct Tail {
    var offset: UInt64 = 0
    var opened = false
    mutating func lines(_ path: String, startWithin limit: UInt64? = nil) -> [[String: Any]] {
        guard let f = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? f.close() }
        let size = (try? f.seekToEnd()) ?? 0
        if !opened { opened = true; if let limit, size > limit { offset = size - limit } }
        if size < offset { offset = 0 }
        guard size > offset, (try? f.seek(toOffset: offset)) != nil, let data = try? f.read(upToCount: 8_000_000),
              let end = data.lastIndex(of: 0x0a) else { return [] }
        offset += UInt64(end - data.startIndex + 1)
        return data[...end].split(separator: 0x0a).compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }
}

/// Has Claude started a command since the prompt appeared? Then you said yes, even if it's still running.
/// Hooks are short-lived shells too, so only ones at least a second old count.
func startedCommand(_ parent: pid_t, since: Double) -> Bool {
    var pids = [pid_t](repeating: 0, count: 512)
    let n = Int(proc_listchildpids(parent, &pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
    for pid in pids.prefix(max(0, min(n, pids.count))) where pid > 0 {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { continue }
        let name = withUnsafeBytes(of: info.pbi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let born = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6
        if ["zsh", "bash", "sh"].contains(name), born > since, Date().timeIntervalSince1970 - born > 1 { return true }
    }
    return false
}

/// The terminal device a process runs in, such as /dev/ttys003.
func terminalDevice(_ pid: pid_t) -> String? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.e_tdev != UInt32.max,
          let name = devname(dev_t(bitPattern: info.e_tdev), S_IFCHR) else { return nil }
    let path = "/dev/" + String(cString: name)
    return path.range(of: #"^/dev/ttys[0-9]+$"#, options: .regularExpression) != nil ? path : nil
}

/// Finds the Terminal tab on that device and brings it forward. It only selects: it never types or runs anything.
func tabScript(_ tty: String) -> String {
    """
    tell application id "com.apple.Terminal"
        repeat with w in windows
            try
                repeat with t in tabs of w
                    if tty of t is "\(tty)" then
                        set selected of t to true
                        if miniaturized of w then set miniaturized of w to false
                        set index of w to 1
                        activate
                        return true
                    end if
                end repeat
            end try
        end repeat
        return false
    end tell
    """
}

final class Store: ObservableObject {
    @Published private(set) var sessions: [Session] = []
    @Published var small = !testing && UserDefaults.standard.bool(forKey: "small") { didSet { if !testing { UserDefaults.standard.set(small, forKey: "small") } } }
    @Published var muted = !testing && UserDefaults.standard.bool(forKey: "muted") { didSet { if !testing { UserDefaults.standard.set(muted, forKey: "muted") } } }
    private var all: [String: Session] = [:]
    private var arrival: [String] = []
    private var events: [String: Tail] = [:]
    private var chats: [String: Tail] = [:]
    private var tints = 0
    private var quietSince = Date()

    func refresh() {
        let fm = FileManager.default
        let now = Date().timeIntervalSince1970
        for file in (try? fm.contentsOfDirectory(at: eventDir, includingPropertiesForKeys: nil)) ?? [] where file.pathExtension == "log" {
            let id = file.deletingPathExtension().lastPathComponent
            if all[id] == nil { all[id] = Session(id: id, tint: tints); arrival.append(id); tints += 1 }
            var s = all[id]!
            let before = s.mood
            for e in events[id, default: Tail()].lines(file.path) { s.apply(e) }
            if !s.transcript.isEmpty {
                for row in chats[id, default: Tail()].lines(s.transcript, startWithin: 3_000_000) { s.read(row) }
            }
            if let p = s.pending.last, p.tool == "Bash", s.pid > 0, startedCommand(s.pid, since: p.at) { s.settle() }

            let gone = s.pid > 0 ? kill(s.pid, 0) != 0 && errno == ESRCH : now - s.lastEvent > 43_200
            if s.ended || gone {
                try? fm.removeItem(at: file)
                all[id] = nil; events[id] = nil; chats[id] = nil
                arrival.removeAll { $0 == id }
                continue
            }
            if s.visible, s.mood == .needsYou, before != .needsYou, now - s.lastEvent < 10, !muted, !testing { NSSound(named: "Glass")?.play() }
            all[id] = s
        }
        let list = arrival.compactMap { all[$0] }.filter(\.visible)
        let sorted = Mood.allInOrder.flatMap { m in list.filter { $0.mood == m } }
        if sorted.map({ [$0.id, $0.name, $0.status] }) != sessions.map({ [$0.id, $0.name, $0.status] }) { sessions = sorted }

        if !sessions.isEmpty { quietSince = Date() }
        else if !testing, Date().timeIntervalSince(quietSince) > 60 { NSApp.terminate(nil) }  // the hook opens it again
        if testing, let d = try? JSONSerialization.data(withJSONObject: sessions.map { ["id": $0.id, "name": $0.name, "status": $0.status] }) {
            try? d.write(to: eventDir.appendingPathComponent("view.json"), options: .atomic)
        }
    }

    /// ×: closes Tally only. The note lists today's sessions, so hook.js keeps Tally closed for them
    /// and opens it again on the first message of a new one.
    func close() {
        let ids = ((try? FileManager.default.contentsOfDirectory(atPath: eventDir.path)) ?? []).filter { $0.hasSuffix(".log") }.map { String($0.dropLast(4)) }
        try? ids.joined(separator: "\n").write(to: eventDir.appendingPathComponent("closed"), atomically: true, encoding: .utf8)
        NSApp.terminate(nil)
    }

    /// ↗
    func open(_ id: String) {
        guard let s = all[id] else { return }
        let ws = NSWorkspace.shared
        func front(_ bundle: String) {
            guard let app = ws.urlForApplication(withBundleIdentifier: bundle) else { return }
            ws.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
        }
        if s.via == "claude-vscode", let code = ws.urlForApplication(withBundleIdentifier: "com.microsoft.VSCode"),
           let link = URL(string: "vscode://anthropic.claude-code/open?session=\(s.id)") {
            // Bring forward the window with this project, then ask Claude's extension to show the chat in it.
            ws.open([URL(fileURLWithPath: s.project)], withApplicationAt: code, configuration: NSWorkspace.OpenConfiguration()) { _, _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { ws.open(link) }
            }
        } else if s.via == "claude-desktop" {
            front("com.anthropic.claudefordesktop")
        } else if s.app == "com.apple.Terminal", let tty = terminalDevice(s.pid) {
            // Ask Terminal for the exact tab. If you said no to that, or the tab is gone, just bring Terminal forward.
            var error: NSDictionary?
            let found = NSAppleScript(source: tabScript(tty))?.executeAndReturnError(&error).booleanValue ?? false
            if error != nil || !found { front(s.app) }
        } else if !s.app.isEmpty {
            front(s.app)
        }
    }
}

extension Mood { static let allInOrder: [Mood] = [.needsYou, .done, .working] }

// MARK: - Look

func hex(_ v: Int) -> Color { Color(red: Double(v >> 16 & 255) / 255, green: Double(v >> 8 & 255) / 255, blue: Double(v & 255) / 255) }
let amber = hex(0xFFB454), green = hex(0x7EE787), clay = hex(0xD97757), ink = hex(0x141414)

final class Stage: ObservableObject { @Published var onScreen = true }
let stage = Stage()

/// A small robot looking over a Terminal window. Working: glances around and the bar moves.
/// Needs you: wide eyes and a blinking antenna. Done: happy eyes and a full bar.
struct Tile: View {
    let mood: Mood
    var seed = 0
    var size: CGFloat = 50
    @ObservedObject private var s = stage

    var body: some View {
        let still = !s.onScreen || mood == .done
        TimelineView(.animation(minimumInterval: 1 / 15, paused: still)) { clock in
            let t = clock.date.timeIntervalSinceReferenceDate + Double(seed) * 0.7
            Canvas { g, box in
                g.scaleBy(x: box.width / 50, y: box.height / 50)
                draw(&g, still ? 0.3 : t)
            }
        }
        .frame(width: size, height: size)
    }

    private func draw(_ g: inout GraphicsContext, _ t: Double) {
        func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ r: Double) -> Path {
            Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: r, style: .continuous)
        }
        func oval(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> Path { Path(ellipseIn: CGRect(x: x - w / 2, y: y - h / 2, width: w, height: h)) }
        func fade(_ top: Color, _ bottom: Color, _ y0: Double, _ y1: Double) -> GraphicsContext.Shading {
            .linearGradient(Gradient(colors: [top, bottom]), startPoint: CGPoint(x: 25, y: y0), endPoint: CGPoint(x: 25, y: y1))
        }
        let cream = hex(0xFFF6EE), shade = hex(0xE2CFC2), glow = hex(0xFFB08F)
        let peek = mood == .needsYou ? abs(sin(t * 4)) * 2 : 0  // pops up when it needs you
        // soft orange glow behind the head
        g.fill(oval(25, 22, 48, 42), with: .radialGradient(Gradient(colors: [clay.opacity(0.55), clay.opacity(0)]), center: CGPoint(x: 25, y: 22), startRadius: 8, endRadius: 23))
        var r = g
        r.translateBy(x: 0, y: -peek)
        // antenna
        var rod = Path(); rod.move(to: CGPoint(x: 18, y: 12)); rod.addLine(to: CGPoint(x: 15, y: 6.5))
        r.stroke(rod, with: .color(shade), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
        let lit = mood != .needsYou || t.truncatingRemainder(dividingBy: 0.8) < 0.5
        r.fill(oval(14.4, 5.4, 5.6, 5.6), with: .color(lit ? (mood == .needsYou ? amber : clay) : clay.opacity(0.35)))
        // head and visor
        r.fill(rect(9.5, 9, 31, 34, 15), with: fade(cream, shade, 9, 36))
        r.fill(rect(13.5, 14.5, 23, 13.5, 6.7), with: .color(ink))
        let blink = mood != .done && t.truncatingRemainder(dividingBy: 3.6) < 0.12
        let look = mood == .working ? sin(t * 1.4) * 1.8 : 0
        for x in [20.0, 30.0] {
            if mood == .done || blink {
                var eye = Path(); eye.move(to: CGPoint(x: x - 2.7, y: 22.6)); eye.addQuadCurve(to: CGPoint(x: x + 2.7, y: 22.6), control: CGPoint(x: x, y: blink ? 22.6 : 17))
                r.stroke(eye, with: .color(glow), style: StrokeStyle(lineWidth: 1.9, lineCap: .round))
            } else {
                r.fill(mood == .needsYou ? oval(x, 21.2, 5, 6.6) : oval(x + look, 21.2, 3.8, 5), with: .color(glow))
            }
        }
        // the Terminal window, with hands resting on it
        g.fill(rect(3, 30, 44, 19, 5), with: fade(hex(0x4A4442), hex(0x2A2625), 30, 49))
        g.fill(rect(4.2, 31.2, 41.6, 16.6, 4), with: .color(hex(0x161313)))
        let pen = StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round)
        var prompt = Path()
        prompt.move(to: CGPoint(x: 9, y: 35)); prompt.addLine(to: CGPoint(x: 12, y: 37.5)); prompt.addLine(to: CGPoint(x: 9, y: 40))
        g.stroke(prompt, with: .color(clay), style: pen)
        if mood != .working || t.truncatingRemainder(dividingBy: 1) < 0.6 {
            var under = Path(); under.move(to: CGPoint(x: 15, y: 40)); under.addLine(to: CGPoint(x: 19, y: 40))
            g.stroke(under, with: .color(clay), style: pen)
        }
        g.fill(rect(8, 43, 34, 2.6, 1.3), with: .color(.white.opacity(0.14)))
        switch mood {
        case .done: g.fill(rect(8, 43, 34, 2.6, 1.3), with: .color(green))
        case .needsYou: g.fill(rect(8, 43, 20, 2.6, 1.3), with: .color(amber))
        case .working: g.fill(rect(8 + (sin(t * 2) + 1) / 2 * 22, 43, 12, 2.6, 1.3), with: .color(clay))  // moving, not a real percentage
        }
        for x in [10.0, 40.0] { g.fill(oval(x, 30.3, 9, 5.8), with: fade(cream, shade, 27.5, 33.5)) }
        if mood != .working {
            g.fill(oval(42, 8.5, 15, 15), with: .color(ink))
            g.fill(oval(42, 8.5, 12.4, 12.4), with: .color(mood == .needsYou ? amber : green))
            g.draw(Text(mood == .needsYou ? "?" : "✓").font(.system(size: 8.6, weight: .black, design: .monospaced)).foregroundColor(ink), at: CGPoint(x: 42, y: 8.5))
        }
    }
}

struct Tool: View {
    let symbol: String, hint: String
    let run: () -> Void
    @State private var over = false
    var body: some View {
        Button(action: run) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).foregroundColor(.white.opacity(over ? 1 : 0.6))
                .frame(width: 24, height: 24).background(RoundedRectangle(cornerRadius: 7).fill(.white.opacity(over ? 0.12 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { over = $0 }.help(hint).accessibilityLabel(hint)
    }
}

struct Panel: View {
    @ObservedObject var store: Store
    let resized: (CGSize) -> Void

    var body: some View {
        Group { if store.small { smallView } else { fullView } }
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ink.opacity(0.97)))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(.white.opacity(0.1)))
            .fixedSize()
            .background(GeometryReader { g in Color.clear.onAppear { resized(g.size) }.onChange(of: g.size) { resized($0) } })
    }

    private var fullView: some View {
        VStack(spacing: 5) {
            HStack(spacing: 2) {
                Text("Tally").font(.system(size: 12, weight: .bold, design: .monospaced)).foregroundColor(.white.opacity(0.9))
                Spacer()
                buttons
            }
            .padding(.leading, 8)
            if store.sessions.isEmpty {
                Text("All quiet").font(.system(size: 12)).foregroundColor(.white.opacity(0.5)).padding(.vertical, 10)
            } else if store.sessions.count > 9 {
                ScrollView { rows }.frame(height: 560)
            } else { rows }
        }
        .padding(8).frame(width: 310)
    }

    private var rows: some View {
        VStack(spacing: 5) {
            ForEach(store.sessions) { s in
                HStack(spacing: 10) {
                    Tile(mood: s.mood, seed: s.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.name).font(.system(size: 12, weight: .semibold, design: .monospaced)).foregroundColor(.white).lineLimit(1)
                        Text(s.status).font(.system(size: 11, design: .monospaced))
                            .foregroundColor(s.mood == .needsYou ? amber : s.mood == .done ? green : .white.opacity(0.55))
                    }
                    Spacer(minLength: 0)
                    Tool(symbol: "arrow.up.forward.app", hint: "Open this session") { store.open(s.id) }
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.white.opacity(s.mood == .needsYou ? 0.1 : 0.045)))
                .help((s.project as NSString).abbreviatingWithTildeInPath)
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: 2) {
            Tool(symbol: store.muted ? "speaker.slash.fill" : "speaker.wave.2.fill", hint: store.muted ? "Turn sound on" : "Mute") { store.muted.toggle() }
            Tool(symbol: store.small ? "chevron.down" : "chevron.up", hint: store.small ? "Expand" : "Shrink") { store.small.toggle() }
            Tool(symbol: "xmark", hint: "Close Tally (your sessions keep running)") { store.close() }
        }
    }

    /// One row, same width: the first robots and the most important status.
    private var smallView: some View {
        let list = store.sessions, asking = list.filter { $0.mood == .needsYou }.count, done = list.filter { $0.mood == .done }.count
        return HStack(spacing: 3) {
            ForEach(list.prefix(3)) { s in Tile(mood: s.mood, seed: s.tint, size: 34).help("\(s.name): \(s.status)") }
            if list.count > 3 { Text("+\(list.count - 3)").font(.system(size: 11, design: .monospaced)).foregroundColor(.white.opacity(0.55)) }
            Text(asking > 0 ? (asking == 1 ? "1 needs you" : "\(asking) need you") : done > 0 ? "\(done) done" : list.isEmpty ? "All quiet" : "Working")
                .font(.system(size: 11, weight: .medium, design: .monospaced)).lineLimit(1)
                .foregroundColor(asking > 0 ? amber : done > 0 ? green : .white.opacity(0.55)).padding(.leading, 9)
            Spacer(minLength: 0)
            buttons
        }
        .padding(.horizontal, 8).padding(.vertical, 5).frame(width: 310)
    }
}

// MARK: - Window

/// Drag it from anywhere, to any screen. A press is held back until it's clear whether it's a click or a drag,
/// so dragging from a button never presses it.
final class FloatingPanel: NSPanel {
    private var press: NSEvent?
    private var dragging = false
    private var clicking = false
    var moved: () -> Void = {}

    override func sendEvent(_ e: NSEvent) {
        switch e.type {
        case .leftMouseDown:
            press = e; dragging = false
        case .leftMouseDragged:
            guard let press else { return super.sendEvent(e) }
            let dx = e.locationInWindow.x - press.locationInWindow.x, dy = e.locationInWindow.y - press.locationInWindow.y
            if dragging || hypot(dx, dy) > 4 {
                dragging = true
                setFrameOrigin(NSPoint(x: frame.minX + dx, y: frame.minY + dy))
            }
        case .leftMouseUp:
            if clicking { clicking = false; return super.sendEvent(e) }
            guard let down = press else { return super.sendEvent(e) }
            press = nil
            if dragging { dragging = false; return moved() }
            clicking = true  // a plain click: hand over the press now and the release right after it
            NSApp.postEvent(e, atStart: true)
            super.sendEvent(down)
        default:
            super.sendEvent(e)
        }
    }
}

final class App: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let store = Store()
    var window: FloatingPanel!
    var timer: Timer?

    func applicationDidFinishLaunching(_ n: Notification) {
        window = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 310, height: 80), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.hidesOnDeactivate = false
        window.moved = { [weak self] in self?.remember() }
        window.delegate = self
        let area = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var corner = NSPoint(x: area.maxX - 16, y: area.maxY - 16)
        if !testing, let saved = UserDefaults.standard.string(forKey: "corner").map(NSPointFromString),
           NSScreen.screens.contains(where: { $0.frame.insetBy(dx: -2, dy: -2).contains(saved) }) { corner = saved }
        window.setFrameOrigin(NSPoint(x: corner.x - 310, y: corner.y - 80))
        try? FileManager.default.removeItem(at: eventDir.appendingPathComponent("closed"))  // open again, however that happened
        store.refresh()
        window.contentView = NSHostingView(rootView: Panel(store: store) { [weak self] size in
            DispatchQueue.main.async { self?.fit(size) }
        })
        if testing { window.alphaValue = 0 }  // there, but invisible
        window.orderFrontRegardless()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.store.refresh()
            if testing { self?.picture(); self?.practiceDrag() }
        }
    }

    /// Grow and shrink from the top-right corner.
    func fit(_ size: CGSize) {
        let f = window.frame
        window.setFrame(NSRect(x: f.maxX - size.width, y: f.maxY - size.height, width: size.width, height: size.height), display: true)
        window.invalidateShadow()
    }

    /// Keeps the spot for next time.
    func remember() {
        if !testing { UserDefaults.standard.set(NSStringFromPoint(NSPoint(x: window.frame.maxX, y: window.frame.maxY)), forKey: "corner") }
    }

    /// If its screen was unplugged, come back to the main one.
    func applicationDidChangeScreenParameters(_ n: Notification) {
        guard let home = NSScreen.main?.visibleFrame, !NSScreen.screens.contains(where: { $0.visibleFrame.intersection(window.frame).width > 60 }) else { return }
        window.setFrameOrigin(NSPoint(x: home.maxX - 16 - window.frame.width, y: home.maxY - 16 - window.frame.height))
        remember()
    }

    func windowDidChangeOcclusionState(_ n: Notification) { stage.onScreen = testing || window.occlusionState.contains(.visible) }

    /// Test copy only: presses at a point, drags by an amount, lets go, and reports what happened.
    func practiceDrag() {
        let ask = eventDir.appendingPathComponent("drag.json")
        guard let d = try? Data(contentsOf: ask), let v = try? JSONSerialization.jsonObject(with: d) as? [String: Double] else { return }
        try? FileManager.default.removeItem(at: ask)
        let before = window.frame, small = store.small
        let start = NSPoint(x: before.width - v["right"]!, y: before.height - v["top"]!)
        func send(_ type: NSEvent.EventType, _ screen: NSPoint) {
            let at = NSPoint(x: screen.x - window.frame.minX, y: screen.y - window.frame.minY)
            NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 1, clickCount: 1, pressure: 1).map(window.sendEvent)
        }
        let from = NSPoint(x: before.minX + start.x, y: before.minY + start.y)
        // spread out like a real hand, not all in one instant
        let still = v["dx"] == 0 && v["dy"] == 0
        send(.leftMouseDown, from)
        if !still {
            for i in 1...10 {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.02) { send(.leftMouseDragged, NSPoint(x: from.x + v["dx"]! * Double(i) / 10, y: from.y + v["dy"]! * Double(i) / 10)) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { send(.leftMouseUp, NSPoint(x: from.x + v["dx"]!, y: from.y + v["dy"]!)) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [self] in
            let out: [String: Any] = ["dx": window.frame.minX - before.minX, "dy": window.frame.maxY - before.maxY, "pressed": store.small != small, "screens": NSScreen.screens.count]
            try? JSONSerialization.data(withJSONObject: out).write(to: eventDir.appendingPathComponent("dragged.json"), options: .atomic)
        }
    }

    /// Test copy only: saves a picture of its own window when asked.
    func picture() {
        let want = eventDir.appendingPathComponent("picture-please")
        guard FileManager.default.fileExists(atPath: want.path), let v = window.contentView,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(v.bounds.width * 2), pixelsHigh: Int(v.bounds.height * 2), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = v.bounds.size
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: eventDir.appendingPathComponent("picture.png"))
        try? FileManager.default.removeItem(at: want)
    }
}

// For testing: print what ↗ would use for a process.
let args = CommandLine.arguments
if args.count == 3, args[1] == "--tab", let pid = pid_t(args[2]) {
    guard let tty = terminalDevice(pid) else { exit(1) }
    print(tty + "\n" + tabScript(tty))
    exit(0)
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
