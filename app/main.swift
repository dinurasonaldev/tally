// Tally: shows which Claude Code sessions need you. Status only: it can't answer or approve anything,
// and it has no network code. hook.js writes the event files this app reads.
import Carbon.HIToolbox
import Cocoa
import Combine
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
    var alerts = 0  // goes up each time it asks or finishes, so each one pops up once
    var prompts: [Double] = []  // your messages since it last finished: the first one started the job
    var started = 0.0, finished = 0.0  // finished is 0 while it runs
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

    /// The app the session runs in.
    var home: String {
        via == "claude-vscode" ? "com.microsoft.VSCode" : via == "claude-desktop" ? "com.anthropic.claudefordesktop" : app
    }

    mutating func settle() { pending = []; if mood == .needsYou { mood = .working } }

    mutating func apply(_ e: [String: Any]) {
        let at = e["at"] as? Double ?? 0
        let was = mood
        lastEvent = at
        if let p = e["project"] as? String { project = p }
        if let t = e["transcript"] as? String, !t.isEmpty { transcript = t }
        if let v = e["via"] as? String { via = v }
        if let a = e["app"] as? String { app = a }
        if let p = e["pid"] as? Int, p > 0 { pid = pid_t(p) }
        switch e["kind"] as? String {
        case "prompt":
            visible = true; lastActive = at; pending = []; mood = .working
            begin(at)
        case "pre":
            visible = true; lastActive = at
            if prompts.isEmpty { begin(at) }  // it picked up again by itself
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
            pending = []; mood = .done; finish(at)
        case "end":
            ended = true
        default: break
        }
        if mood != .working, mood != was || e["kind"] as? String == "ask" { alerts += 1 }
    }

    private mutating func begin(_ at: Double) { prompts.append(at); started = prompts[0]; finished = 0 }
    private mutating func finish(_ at: Double) { prompts = []; finished = at }

    /// Chat file lines: the session's title, and Esc (which has no hook of its own).
    mutating func read(_ row: [String: Any]) {
        switch row["type"] as? String {
        case "ai-title": if !renamed, let t = row["aiTitle"] as? String { title = t }
        case "custom-title": if let t = row["customTitle"] as? String, !t.isEmpty { title = t; renamed = true }
        case "user":
            guard let content = (row["message"] as? [String: Any])?["content"] else { return }
            let texts = (content as? String).map { [$0] } ?? (content as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
            guard texts.contains(where: { $0.hasPrefix("[Request interrupted by user") }),
                  let stamp = row["timestamp"] as? String, let when = isoDate.date(from: stamp)?.timeIntervalSince1970 else { return }
            if when > lastActive {
                pending = []; mood = .done
                if finished == 0 { finish(when) }
            } else if let first = prompts.first(where: { $0 > when }) {  // stopped, then given a new job
                prompts.removeAll { $0 <= when }; started = first
            }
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

/// The tab you're looking at in Terminal. Only asks if you've already allowed it, so a pop-up never causes a permission prompt.
func selectedTerminalTab() -> String? {
    let terminal = NSAppleEventDescriptor(bundleIdentifier: "com.apple.Terminal")
    guard AEDeterminePermissionToAutomateTarget(terminal.aeDesc, typeWildCard, typeWildCard, false) == noErr else { return nil }
    let source = """
    with timeout of 1 second
        tell application id "com.apple.Terminal" to get tty of selected tab of front window
    end timeout
    """
    var error: NSDictionary?
    return NSAppleScript(source: source)?.executeAndReturnError(&error).stringValue
}

/// A pop-up for one session.
struct Card: Identifiable, Equatable {
    let id: String
    var name: String
    let mood: Mood
    let status: String
    let tint: Int
    let started: Double, finished: Double
    var until: Double?  // nil: stays until you answer
}

final class Store: ObservableObject {
    @Published private(set) var sessions: [Session] = []
    @Published private(set) var cards: [Card] = []
    var hovered: String?  // a card under the mouse doesn't leave
    private var seen: [String: Int] = [:]
    private var held: Set<String> = []  // questions you were already looking at: they pop up if you leave without answering
    private var ticks = 0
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
        updateCards(now)
        let list = arrival.compactMap { all[$0] }.filter(\.visible)
        let sorted = Mood.allInOrder.flatMap { m in list.filter { $0.mood == m } }
        func shown(_ s: Session) -> [String] { [s.id, s.name, s.status, "\(s.started)", "\(s.finished)"] }
        if sorted.map(shown) != sessions.map(shown) { sessions = sorted }

        if !sessions.isEmpty { quietSince = Date() }
        else if !testing, Date().timeIntervalSince(quietSince) > 60 { NSApp.terminate(nil) }  // the hook opens it again
        if testing { try? JSONSerialization.data(withJSONObject: cards.map(\.id)).write(to: eventDir.appendingPathComponent("cards.json"), options: .atomic) }
        if testing, let d = try? JSONSerialization.data(withJSONObject: sessions.map { ["id": $0.id, "name": $0.name, "status": $0.status, "started": $0.started, "finished": $0.finished] as [String: Any] }) {
            try? d.write(to: eventDir.appendingPathComponent("view.json"), options: .atomic)
        }
    }

    private func updateCards(_ now: Double) {
        ticks += 1
        var next = cards.filter { c in
            guard let s = all[c.id], s.mood == c.mood else { return false }  // answered, or moved on
            return c.until.map { $0 > now || hovered == c.id } ?? true
        }
        if !next.contains(where: { $0.id == hovered }) { hovered = nil }  // it left from under the mouse
        for i in next.indices { next[i].name = all[next[i].id]!.name }
        held = held.filter { all[$0]?.mood == .needsYou }
        func show(_ s: Session) {
            next.removeAll { $0.id == s.id }
            next.append(Card(id: s.id, name: s.name, mood: s.mood, status: s.status, tint: s.tint, started: s.started, finished: s.finished, until: s.mood == .done ? now + 6 : nil))
        }
        for s in arrival.compactMap({ all[$0] }) where s.visible {
            if s.alerts != seen[s.id, default: 0] {
                seen[s.id] = s.alerts
                if s.mood == .needsYou {
                    if next.contains(where: { $0.id == s.id }) { continue }
                    if looking(at: s) { held.insert(s.id) } else { show(s) }
                } else if s.mood == .done, now - s.lastEvent < 10, !looking(at: s) {
                    show(s)
                }
            } else if held.contains(s.id), ticks % 4 == 0, !looking(at: s) {
                held.remove(s.id); show(s)
            }
        }
        if next != cards { cards = next }
    }

    /// Exact for Terminal tabs. Other apps don't say which chat is showing, so there it only counts
    /// when the app is in front and this is its only session.
    private func looking(at s: Session) -> Bool {
        if testing { return (try? String(contentsOf: eventDir.appendingPathComponent("looking"), encoding: .utf8)) == s.id }
        guard !s.home.isEmpty, NSWorkspace.shared.frontmostApplication?.bundleIdentifier == s.home else { return false }
        if s.home == "com.apple.Terminal", let mine = terminalDevice(s.pid), let current = selectedTerminalTab() { return mine == current }
        return all.values.filter { $0.visible && $0.home == s.home }.count == 1
    }

    func dismiss(_ id: String) { hovered = nil; held.remove(id); cards.removeAll { $0.id == id } }

    /// Quit: closes Tally only. The note lists today's sessions, so hook.js keeps Tally closed for them
    /// and opens it again on the first message of a new one.
    func close() {
        let ids = ((try? FileManager.default.contentsOfDirectory(atPath: eventDir.path)) ?? []).filter { $0.hasSuffix(".log") }.map { String($0.dropLast(4)) }
        try? ids.joined(separator: "\n").write(to: eventDir.appendingPathComponent("closed"), atomically: true, encoding: .utf8)
        NSApp.terminate(nil)
    }

    /// ↗
    func open(_ id: String) {
        dismiss(id)
        guard let s = all[id] else { return }
        if testing { try? id.write(to: eventDir.appendingPathComponent("opened"), atomically: true, encoding: .utf8); return }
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

/// 45s, 28m 56s, 1h 04m
func duration(_ seconds: Double) -> String {
    let t = max(0, Int(seconds))
    return t < 60 ? "\(t)s" : t < 3600 ? "\(t / 60)m \(t % 60)s" : String(format: "%dh %02dm", t / 3600, t % 3600 / 60)
}

/// How long the job has been running, or how long it took.
struct Clock: View {
    let started: Double, finished: Double
    var body: some View {
        Group {
            if finished > 0 { Text(duration(finished - started)) } else {
                TimelineView(.periodic(from: Date(timeIntervalSince1970: started), by: 1)) { Text(duration($0.date.timeIntervalSince1970 - started)) }
            }
        }
        .font(.system(size: 11, design: .monospaced)).foregroundColor(.white.opacity(0.55)).fixedSize()
        .help(finished > 0 ? "How long it took" : "How long it's been running")
    }
}

/// Robot, name, time and status: the same in a pop-up and in the list.
struct Summary: View {
    let name: String, status: String, mood: Mood, tint: Int, started: Double, finished: Double
    var body: some View {
        HStack(spacing: 10) {
            Tile(mood: mood, seed: tint)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(name).font(.system(size: 12, weight: .semibold, design: .monospaced)).foregroundColor(.white).lineLimit(1)
                    if started > 0 { Clock(started: started, finished: finished) }
                }
                Text(status).font(.system(size: 11, design: .monospaced))
                    .foregroundColor(mood == .needsYou ? amber : mood == .done ? green : .white.opacity(0.55))
            }
            Spacer(minLength: 0)
        }
    }
}

/// Click anywhere to open the session. Lights up under the mouse to show it.
struct Clickable: ViewModifier {
    let radius: CGFloat
    let run: () -> Void
    @State private var over = false
    func body(content: Content) -> some View {
        content
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(.white.opacity(over ? 0.07 : 0)).allowsHitTesting(false))
            .contentShape(Rectangle())
            .onTapGesture(perform: run)
            .onHover { over = $0 }
            .accessibilityAction(.default, run)
    }
}

extension View {
    func box() -> some View {
        background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ink.opacity(0.97)))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(.white.opacity(0.14)))
    }
}

/// The pop-ups, one per session, stacked at the top right.
struct Cards: View {
    static let width: CGFloat = 350, height: CGFloat = 64, gap: CGFloat = 8, most = 6
    @ObservedObject var store: Store

    var body: some View {
        VStack(spacing: Self.gap) {
            ForEach(store.cards.prefix(Self.most)) { c in
                HStack(spacing: 0) {
                    Summary(name: c.name, status: c.status, mood: c.mood, tint: c.tint, started: c.started, finished: c.finished)
                    Tool(symbol: "arrow.up.forward.app", hint: "Open this session") { store.open(c.id) }
                    Tool(symbol: "xmark", hint: "Dismiss") { store.dismiss(c.id) }
                }
                .padding(.horizontal, 8).frame(width: Self.width, height: Self.height)
                .box()
                .modifier(Clickable(radius: 11) { store.open(c.id) })
                .onHover { store.hovered = $0 ? c.id : store.hovered == c.id ? nil : store.hovered }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.easeOut(duration: 0.25), value: store.cards.map(\.id))
    }
}

/// The full list, under the menu bar icon.
struct Panel: View {
    @ObservedObject var store: Store
    let opened: () -> Void
    let resized: (CGSize) -> Void

    var body: some View {
        VStack(spacing: 5) {
            HStack(spacing: 2) {
                Text("Tally").font(.system(size: 12, weight: .bold, design: .monospaced)).foregroundColor(.white.opacity(0.9))
                Spacer()
                Tool(symbol: store.muted ? "speaker.slash.fill" : "speaker.wave.2.fill", hint: store.muted ? "Turn sound on" : "Mute") { store.muted.toggle() }
                Tool(symbol: "power", hint: "Quit Tally (your sessions keep running)") { store.close() }
            }
            .padding(.leading, 8)
            if store.sessions.isEmpty {
                Text("All quiet").font(.system(size: 12)).foregroundColor(.white.opacity(0.5)).padding(.vertical, 10)
            } else if store.sessions.count > 9 {
                ScrollView { rows }.frame(height: 560)
            } else { rows }
        }
        .padding(8).frame(width: Cards.width)
        .box()
        .fixedSize()
        .background(GeometryReader { g in Color.clear.onAppear { resized(g.size) }.onChange(of: g.size) { resized($0) } })
    }

    private var rows: some View {
        VStack(spacing: 5) {
            ForEach(store.sessions) { s in
                HStack(spacing: 0) {
                    Summary(name: s.name, status: s.status, mood: s.mood, tint: s.tint, started: s.started, finished: s.finished)
                    Tool(symbol: "arrow.up.forward.app", hint: "Open this session") { opened(); store.open(s.id) }
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.white.opacity(s.mood == .needsYou ? 0.1 : 0.045)))
                .modifier(Clickable(radius: 7) { opened(); store.open(s.id) })
                .help((s.project as NSString).abbreviatingWithTildeInPath)
            }
        }
    }
}

/// The robot's head for the menu bar. macOS colors it to suit the bar.
func menuBarIcon() -> NSImage {
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
        NSColor.black.set()
        let rod = NSBezierPath(); rod.move(to: NSPoint(x: 6.5, y: 13)); rod.line(to: NSPoint(x: 5.2, y: 15.5)); rod.lineWidth = 1.3; rod.stroke()
        NSBezierPath(ovalIn: NSRect(x: 3.6, y: 14.6, width: 2.8, height: 2.8)).fill()
        let head = NSBezierPath(roundedRect: NSRect(x: 2, y: 2, width: 14, height: 11.5), xRadius: 4.5, yRadius: 4.5)
        for x in [5.4, 10.2] { head.append(NSBezierPath(ovalIn: NSRect(x: x, y: 6, width: 2.4, height: 3.8))) }
        head.windingRule = .evenOdd
        head.fill()
        return true
    }
    image.isTemplate = true
    image.accessibilityDescription = "Tally"
    return image
}

// MARK: - Windows

/// Buttons work on the first click, without taking you out of the app you're in.
final class Host<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

func overlay() -> NSPanel {
    let w = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 310, height: 80), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    w.level = .statusBar
    w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    w.isOpaque = false
    w.backgroundColor = .clear
    w.hidesOnDeactivate = false
    w.isReleasedWhenClosed = false
    if testing { w.alphaValue = 0; w.ignoresMouseEvents = true }  // there, but invisible
    return w
}

final class App: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let store = Store()
    let cards = overlay(), list = overlay()
    var item: NSStatusItem?
    var timer: Timer?
    var outside: Any?
    var watching: [AnyCancellable] = []
    var hotKey: EventHotKeyRef?
    var listOpen = false

    func applicationDidFinishLaunching(_ n: Notification) {
        try? FileManager.default.removeItem(at: eventDir.appendingPathComponent("closed"))  // open again, however that happened
        cards.hasShadow = false  // it would lag behind the sliding
        cards.delegate = self; list.delegate = self
        cards.contentView = Host(rootView: Cards(store: store))
        list.contentView = Host(rootView: Panel(store: store, opened: { [weak self] in self?.showList(false) }) { [weak self] size in
            DispatchQueue.main.async { self?.list.setContentSize(size); self?.placeList() }
        })
        if !testing {
            let i = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            i.button?.image = menuBarIcon()
            i.button?.imagePosition = .imageLeading
            i.button?.target = self
            i.button?.action = #selector(toggleList)
            i.button?.toolTip = "Tally (⌥⌘T)"
            item = i
            registerHotKey()
        }
        // @Published announces a change just before it happens, so look on the next turn.
        store.$cards.map { min($0.count, Cards.most) }.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.placeCards() }.store(in: &watching)
        store.$sessions.map { $0.filter { $0.mood != .working }.count }.removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] n in self?.item?.button?.title = n > 0 ? " \(n)" : "" }.store(in: &watching)
        store.refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.store.refresh()
            if testing { self?.picture(); self?.practice() }
        }
    }

    /// hook.js opens Tally.app with every message you send, so this must not show anything.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool { false }

    /// Top right of the screen you're using. Grows at once, but shrinks only after the leaving card has slid away.
    func placeCards() {
        let n = min(store.cards.count, Cards.most)
        if n == 0 || listOpen {  // the list already shows them
            DispatchQueue.main.asyncAfter(deadline: .now() + (listOpen ? 0 : 0.3)) { [self] in
                if listOpen || store.cards.isEmpty { cards.orderOut(nil); store.hovered = nil; updateStage() }
            }
            return
        }
        let height = CGFloat(n) * (Cards.height + Cards.gap) - Cards.gap
        guard let area = (cards.isVisible ? cards.screen : nil)?.visibleFrame ?? NSScreen.main?.visibleFrame else { return }
        if cards.isVisible, height < cards.frame.height {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [self] in
                if min(store.cards.count, Cards.most) == n { setCards(area, height) }
            }
        } else { setCards(area, height) }
        cards.orderFrontRegardless()
        updateStage()
    }

    private func setCards(_ area: NSRect, _ height: CGFloat) {
        cards.setFrame(NSRect(x: area.maxX - 12 - Cards.width, y: area.maxY - 10 - height, width: Cards.width, height: height), display: true)
    }

    @objc func toggleList() { showList(!listOpen) }

    func showList(_ on: Bool) {
        listOpen = on
        outside.map(NSEvent.removeMonitor); outside = nil
        if on {
            placeList()
            list.orderFrontRegardless()
            outside = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                // A click on the icon itself is handled by toggleList.
                if let icon = self?.item?.button?.window?.frame, icon.contains(NSEvent.mouseLocation) { return }
                self?.showList(false)
            }
        } else { list.orderOut(nil) }
        placeCards()
        updateStage()
    }

    /// Under the icon, or at the top right if the icon is on another screen or hidden by the notch.
    func placeList() {
        guard let area = NSScreen.main?.visibleFrame else { return }
        let size = list.frame.size
        var x = area.maxX - 12 - size.width
        if let icon = item?.button?.window?.frame, icon.midX > area.minX, icon.midX < area.maxX { x = min(x, max(area.minX + 12, icon.midX - size.width / 2)) }
        list.setFrameOrigin(NSPoint(x: x, y: area.maxY - 6 - size.height))
        list.invalidateShadow()
    }

    /// ⌥⌘T from any app. This kind of shortcut needs no permission and can't see other keys.
    func registerHotKey() {
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in delegate.toggleList(); return noErr }, 1, &pressed, nil, nil)
        let id = EventHotKeyID(signature: 0x54414C59, id: 1)  // "TALY"
        RegisterEventHotKey(UInt32(kVK_ANSI_T), UInt32(cmdKey | optionKey), id, GetApplicationEventTarget(), 0, &hotKey)
    }

    func updateStage() { stage.onScreen = testing || [cards, list].contains { $0.isVisible && $0.occlusionState.contains(.visible) } }
    func windowDidChangeOcclusionState(_ n: Notification) { updateStage() }
    func applicationDidChangeScreenParameters(_ n: Notification) {
        cards.orderOut(nil)  // so it picks the screen again
        placeCards(); placeList()
    }

    /// Test copy only: {"toggle": 1} shows or hides the list, {"reopen": 1} is what hook.js causes; otherwise clicks a point in the cards or the list.
    func practice() {
        let ask = eventDir.appendingPathComponent("click.json")
        guard let d = try? Data(contentsOf: ask), let v = try? JSONSerialization.jsonObject(with: d) as? [String: Double] else { return }
        try? FileManager.default.removeItem(at: ask)
        if v["toggle"] != nil { toggleList() } else if v["reopen"] != nil { _ = applicationShouldHandleReopen(NSApp, hasVisibleWindows: false) } else {
            let w = listOpen ? list : cards
            let at = NSPoint(x: w.frame.width - v["right"]!, y: w.frame.height - v["top"]!)
            func send(_ type: NSEvent.EventType) {
                NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                   context: nil, eventNumber: 1, clickCount: 1, pressure: 1).map(w.sendEvent)
            }
            send(.leftMouseDown)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { send(.leftMouseUp) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
            let out: [String: Any] = ["list": list.isVisible, "cards": cards.isVisible, "height": cards.frame.height]
            try? JSONSerialization.data(withJSONObject: out).write(to: eventDir.appendingPathComponent("clicked.json"), options: .atomic)
        }
    }

    /// Test copy only: saves a picture of its own window when asked.
    func picture() {
        let want = eventDir.appendingPathComponent("picture-please")
        guard FileManager.default.fileExists(atPath: want.path), let v = (listOpen ? list : cards).contentView,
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
