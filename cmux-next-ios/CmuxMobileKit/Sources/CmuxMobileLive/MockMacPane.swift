// DEBUG and Demo builds only: the mock Mac's sizing pane is never compiled into Production.
#if os(iOS) && DEBUG
import CmuxMobileDesign
import Foundation

/// Mock mode's Mac with a terminal pane of its own (`-cmux-mobile-mock-mac-terminals pane`).
///
/// The Mac shares each terminal's grid the way its daemon does under the default
/// `smallest` policy: the Mac's pane (`-cmux-mobile-mock-mac-pane COLSxROWS`, 36x14 by
/// default; `none` for a pane that is not on screen) and every phone that claims a size
/// count; the grid is their smallest, never narrower than a counting phone, and at least
/// 40 columns while any counting view is that wide. A claim ends with its release, its
/// 8 s lease, or its channel. A grid change reaches every attached phone as `resized`
/// with a replay, as the daemon sends it, and a full-screen app (Claude Code's layout:
/// a transcript, a rule, the prompt, a rule, the mode line) redraws only when its grid
/// changes, as an idle agent does. `-cmux-mobile-mock-mac-script "SECONDS:pane=COLSxROWS;SECONDS:other=none;..."`
/// changes the Mac's pane (`none`: not on screen) or a second phone's claim (`other`, the
/// foldable's narrow outer display) that many seconds after the first attach.
///
/// The link is a real one's: each request reaches the Mac and each line reaches the phone
/// `-cmux-mobile-mock-mac-latency-ms` later (120 ms by default), in order. A resize reaches
/// the app as a real one does: the `resized` replay is the screen the app drew at the old
/// grid, and the app draws its new frame at the new grid 80 ms later.
///
/// `-cmux-mobile-mock-mac-theme dark|light|#rrggbb`: the Mac sends its terminal theme, as a real
/// Mac does on every link (each terminal surface then applies it as it is made); `#rrggbb` is the
/// theme's background.
///
/// `-cmux-mobile-mock-mac-screen shell`: a shell at its prompt on the primary screen instead of
/// the full-screen app (four lines, the cursor on the last).
///
/// With `-cmux-edge-probe`, the PTY's grid of the terminal a phone claimed last is `macPTY`
/// and each surface's is `macPTY<surface>`; `macPTYLog` is every grid each PTY took, in
/// order (EdgeSwipeProbe).
final class MockMacPane: @unchecked Sendable {
    struct Grid: Equatable, Sendable, CustomStringConvertible {
        var columns: Int
        var rows: Int
        var description: String { "\(columns)x\(rows)" }

        static func parse(_ text: String?) -> Grid? {
            guard let parts = text?.split(separator: "x"), parts.count == 2,
                  let columns = Int(parts[0]), let rows = Int(parts[1]), columns > 0, rows > 0 else { return nil }
            return Grid(columns: columns, rows: rows)
        }
    }

    private final class Viewer {
        let channel: FloodChannel
        var surfaces: Set<Int> = []
        var claims: [Int: (grid: Grid, renewed: Date)] = [:]
        init(channel: FloodChannel) { self.channel = channel }
        var id: String { "phone-\(channel.id)" }
    }

    static let leaseSeconds: TimeInterval = 8
    private let lock = NSLock()
    /// The Mac pane's own grid; nil when the pane is not on screen (it does not count).
    private var pane: Grid?
    private var script: [(at: Double, what: String, grid: Grid?)] = []
    private var scriptStarted = false
    private var viewers: [UInt32: Viewer] = [:]
    private var ptys: [Int: Grid] = [:]
    private var generations: [Int: Int] = [:]
    private var otherPhone: Grid?
    private var nextChannel: UInt32 = 1
    /// The surface a phone claimed last (the page on screen): its PTY is the probe's `macPTY`.
    private var claimedSurface: Int?
    private var tick = 0
    private var timer: DispatchSourceTimer?
    /// The grid each surface's app last drew its frame at (the replay's layout).
    private var drawn: [Int: Grid] = [:]
    /// One direction of the link each way: lines in order, `latency` late.
    private let wire = DispatchQueue(label: "mock-mac-pane.wire")
    private let latency: Double
    private var lastDeadline = DispatchTime.now()
    /// What reached the Mac, newest last (the probe's `macLog`): `ch<channel>:<what>`.
    private var journal: [String] = []

    /// Notes `entry` in the journal and the probe. Under `lock`.
    private func note(_ entry: String) {
        journal.append(entry)
        if journal.count > 24 { journal.removeFirst(journal.count - 24) }
        let line = journal.joined(separator: ",")
        DispatchQueue.main.async { EdgeSwipeProbe.set("macLog", line) }
    }

    /// Every grid a surface's PTY took, oldest first (the probe's `macPTYLog`): `<surface>:<grid>`.
    /// Each change after a surface's first is a resize the app in it answers with a redraw.
    private var ptyJournal: [String] = []

    /// Notes the grid `surface`'s PTY has now. Under `lock`.
    private func notePTY(_ surface: Int) {
        guard let grid = ptys[surface] else { return }
        ptyJournal.append("\(surface):\(grid)")
        if ptyJournal.count > 24 { ptyJournal.removeFirst(ptyJournal.count - 24) }
        let line = ptyJournal.joined(separator: ",")
        DispatchQueue.main.async { EdgeSwipeProbe.set("macPTYLog", line) }
    }

    init() {
        let defaults = UserDefaults.standard
        let paneText = defaults.string(forKey: "cmux-mobile-mock-mac-pane")
        pane = paneText == "none" ? nil : Grid.parse(paneText) ?? Grid(columns: 36, rows: 14)
        let ms = defaults.object(forKey: "cmux-mobile-mock-mac-latency-ms") == nil ? 120 : defaults.integer(forKey: "cmux-mobile-mock-mac-latency-ms")
        latency = Double(max(0, ms)) / 1000
        for step in (defaults.string(forKey: "cmux-mobile-mock-mac-script") ?? "").split(separator: ";") {
            let parts = step.split(separator: ":")
            guard parts.count == 2, let at = Double(parts[0]) else { continue }
            let change = parts[1].split(separator: "=")
            guard change.count == 2 else { continue }
            script.append((at, String(change[0]), Grid.parse(String(change[1]))))
        }
        if let look = defaults.string(forKey: "cmux-mobile-mock-mac-theme") {
            // A `#rrggbb` is a theme's background (one of the Mac's bundled themes, ComposerTallRimUITests).
            let background = CmuxMobileTerminalTheme.rgb(look) != nil ? look.lowercased() : look == "light" ? "#fdf6e3" : "#1e1e1e"
            let dark = CmuxMobileTerminalTheme(lines: ["background = \(background)", "foreground = #808080"])?.isDark ?? true
            let foreground = dark ? "#d4d4d4" : "#586e75"
            let appearance = CmuxMobileMacAppearance(
                theme: .init(background: background, foreground: foreground, palette: (0..<8).map { _ in foreground }),
                terminal: ["background = \(background)", "foreground = \(foreground)"])
            // Every mock workspace is on "mac-studio" (MockData).
            DispatchQueue.main.async { MainActor.assumeIsolated { CmuxMobileTerminalThemes.shared.apply(appearance, macID: "mac-studio") } }
        }
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + 0.8, repeating: 0.8)
        timer.setEventHandler { [weak self] in self?.heartbeat() }
        timer.resume()
        self.timer = timer
    }

    deinit { timer?.cancel() }

    /// A new channel to the Mac's daemon (one per attach, as the link opens one).
    func open() -> FloodChannel {
        let channel: FloodChannel = lock.withLock {
            let channel = FloodChannel(id: nextChannel)
            nextChannel += 1
            viewers[channel.id] = Viewer(channel: channel)
            return channel
        }
        channel.onSend = { [weak self, weak channel] line in
            guard let self, let channel else { return }
            self.later { self.request(line, on: channel) }
        }
        return channel
    }

    /// `work` a link's latency from now, after everything scheduled before it.
    private func later(_ extra: Double = 0, _ work: @escaping @Sendable () -> Void) {
        let deadline: DispatchTime = lock.withLock {
            let at = max(DispatchTime.now() + latency + extra, lastDeadline + .microseconds(1))
            lastDeadline = at
            return at
        }
        wire.asyncAfter(deadline: deadline, execute: work)
    }

    /// Lines to the phone, a link's latency from now.
    private func send(_ channel: FloodChannel, _ lines: [Data]) {
        later { channel.push(lines) }
    }

    /// Another phone shows the terminal (`grid`) or stops (nil), or the Mac's pane changes.
    private func apply(_ what: String, _ grid: Grid?) {
        let changed: [Int] = lock.withLock {
            if what == "pane" { pane = grid } else { otherPhone = grid }
            return Array(ptys.keys).filter { recompute($0) }
        }
        DispatchQueue.main.async { EdgeSwipeProbe.set("macScript", "\(what)=\(grid?.description ?? "none")") }
        for surface in changed { announce(surface) }
    }

    /// The script's clock starts at the first attach.
    private func startScript() {
        let steps: [(at: Double, what: String, grid: Grid?)] = lock.withLock {
            guard !scriptStarted else { return [] }
            scriptStarted = true
            return script
        }
        for step in steps {
            DispatchQueue.global().asyncAfter(deadline: .now() + step.at) { [weak self] in self?.apply(step.what, step.grid) }
        }
    }

    // MARK: Requests

    private func request(_ line: Data, on channel: FloodChannel) {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let id = object["id"] as? String, let cmd = object["cmd"] as? String else { return }
        func reply(_ data: [String: Any]) -> Data { Self.line(["id": id, "ok": true, "data": data]) }
        let surface = object["surface"] as? Int
        let size = (object["cols"] as? Int).flatMap { columns in (object["rows"] as? Int).map { Grid(columns: columns, rows: $0) } }
        switch cmd {
        case "identify":
            send(channel, [reply(["capabilities": ["attach-initial-size", "size-lease-v2", "size-lease-v1", "shared-sizing-v1"]])])
        case "attach-surface":
            guard let surface else { return send(channel, [reply([:])]) }
            let (grid, state, participant, changed, layout): (Grid, [String: Any], String, Bool, Grid) = lock.withLock {
                let viewer = viewers[channel.id]
                note("ch\(channel.id):attach\(surface)@\(size?.description ?? "-")")
                viewer?.surfaces.insert(surface)
                if let size {
                    viewer?.claims[surface] = (size, Date())
                    claimedSurface = surface
                }
                if ptys[surface] == nil {
                    ptys[surface] = pane ?? Grid(columns: 80, rows: 24)
                    notePTY(surface)
                }
                let changed = recompute(surface)
                // crash-allow: recompute set it
                let grid = ptys[surface]!
                return (grid, sizeState(surface), viewer?.id ?? "phone", changed, drawn[surface] ?? grid)
            }
            send(channel, [
                Self.line(["event": "vt-state", "surface": surface, "cols": grid.columns, "rows": grid.rows,
                           "data": Data(Self.replay(layout, in: grid, tick: 0).utf8).base64EncodedString()]),
                reply(["lease": "mock-\(surface)", "participant": participant, "size_state": state]),
            ])
            if changed { announce(surface, except: channel.id) }
            if changed || layout != grid { repaint(surface) }
            probe(surface)
            startScript()
        case "resize-surface":
            guard let surface, let size else { return send(channel, [reply([:])]) }
            let changed: Bool = lock.withLock {
                if viewers[channel.id]?.claims[surface]?.grid != size { note("ch\(channel.id):resize\(surface)@\(size)") }
                viewers[channel.id]?.claims[surface] = (size, Date())
                claimedSurface = surface
                return recompute(surface)
            }
            send(channel, [reply(["accepted": true, "reservation_id": NSNull(), "outcome": "applied"])])
            if changed { announce(surface) }
            probe(surface)
        case "release-surface-size":
            guard let surface else { return send(channel, [reply([:])]) }
            let changed: Bool = lock.withLock {
                note("ch\(channel.id):release\(surface)")
                viewers[channel.id]?.claims[surface] = nil
                return recompute(surface)
            }
            send(channel, [reply([:])])
            if changed { announce(surface) }
        default:
            send(channel, [reply([:])])
        }
    }

    // MARK: Sizing (the daemon's `smallest`)

    /// The PTY grid now; true when it changed. Under `lock`.
    private func recompute(_ surface: Int) -> Bool {
        var counting: [(grid: Grid, handheld: Bool)] = pane.map { [($0, false)] } ?? []
        for viewer in viewers.values {
            if let claim = viewer.claims[surface] { counting.append((claim.grid, true)) }
        }
        if let otherPhone { counting.append((otherPhone, true)) }
        let old = ptys[surface]
        guard !counting.isEmpty else { return false }
        var columns = counting.map(\.grid.columns).min() ?? 80
        let rows = counting.map(\.grid.rows).min() ?? 24
        if let floor = counting.filter(\.handheld).map(\.grid.columns).min() { columns = max(columns, floor) }
        if counting.contains(where: { $0.grid.columns >= 40 }) { columns = max(columns, 40) }
        let grid = Grid(columns: columns, rows: rows)
        guard grid != old else { return false }
        ptys[surface] = grid
        generations[surface, default: 0] += 1
        notePTY(surface)
        return true
    }

    /// The `size-state` object for `surface`. Under `lock`.
    private func sizeState(_ surface: Int) -> [String: Any] {
        let grid = ptys[surface] ?? Grid(columns: 80, rows: 24)
        var participants: [[String: Any]] = []
        var owners: [String] = []
        func add(_ id: String, kind: String, name: String, viewport: Grid?) {
            var row: [String: Any] = ["id": id, "device_kind": kind, "device_name": name, "counts": viewport != nil]
            if let viewport {
                row["viewport"] = ["cols": viewport.columns, "rows": viewport.rows]
                if viewport.columns == grid.columns || viewport.rows == grid.rows { owners.append(id) }
            }
            participants.append(row)
        }
        add("mac", kind: "mac", name: "Demo Mac", viewport: pane)
        for viewer in viewers.values.sorted(by: { $0.channel.id < $1.channel.id }) where viewer.surfaces.contains(surface) {
            add(viewer.id, kind: "iphone", name: "demo iPhone", viewport: viewer.claims[surface]?.grid)
        }
        if let otherPhone { add("phone-other", kind: "iphone", name: "Other iPhone", viewport: otherPhone) }
        return ["generation": generations[surface] ?? 0, "cols": grid.columns, "rows": grid.rows,
                "reason": "smallest", "owners": owners, "policy": ["mode": "smallest"], "participants": participants]
    }

    /// Tells every phone attached to `surface` its new grid, as the daemon does: a `resized`
    /// whose replay is the screen the app drew at its old grid, then the size state; the app
    /// draws its new frame 80 ms later.
    private func announce(_ surface: Int, except: UInt32? = nil) {
        let (grid, layout, state, channels): (Grid?, Grid?, [String: Any], [FloodChannel]) = lock.withLock {
            (ptys[surface], drawn[surface], sizeState(surface),
             viewers.values.filter { $0.surfaces.contains(surface) && $0.channel.id != except }.map(\.channel))
        }
        guard let grid else { return }
        let replay = Data(Self.replay(layout ?? grid, in: grid, tick: lock.withLock { tick }).utf8).base64EncodedString()
        for channel in channels {
            send(channel, [
                Self.line(["event": "resized", "surface": surface, "cols": grid.columns, "rows": grid.rows, "replay": replay]),
                Self.line(["event": "size-state", "surface": surface, "state": state, "self_participant": "phone-\(channel.id)"]),
            ])
        }
        repaint(surface)
        probe(surface)
    }

    /// The app's answer to a new grid (SIGWINCH): its frame at the PTY's grid, 80 ms later.
    private func repaint(_ surface: Int) {
        later(0.08) { [weak self] in self?.draw(surface, clear: true) }
    }

    /// The app draws a frame at the PTY's grid now; every phone attached to `surface` gets it.
    private func draw(_ surface: Int, clear: Bool) {
        let (grid, tick, channels): (Grid?, Int, [FloodChannel]) = lock.withLock {
            drawn[surface] = ptys[surface]
            return (ptys[surface], self.tick, viewers.values.filter { $0.surfaces.contains(surface) }.map(\.channel))
        }
        // A shell at its prompt draws nothing for a new grid.
        guard let grid, !Self.shell else { return }
        let data = Data(((clear ? "\u{1B}[2J" : "") + Self.frame(grid, tick: tick, replay: false)).utf8).base64EncodedString()
        for channel in channels {
            channel.push([Self.line(["event": "output", "surface": surface, "data": data])])
        }
    }

    /// Leases and closed channels end their claims.
    private func heartbeat() {
        let now = Date()
        let changed: [Int] = lock.withLock {
            tick += 1
            var touched = Set<Int>()
            for (id, viewer) in viewers {
                if viewer.channel.isClosed {
                    note("ch\(id):closed")
                    touched.formUnion(viewer.claims.keys)
                    viewers[id] = nil
                    continue
                }
                for (surface, claim) in viewer.claims where now.timeIntervalSince(claim.renewed) > Self.leaseSeconds {
                    note("ch\(id):expired\(surface)")
                    viewer.claims[surface] = nil
                    touched.insert(surface)
                }
            }
            let changed = touched.filter { recompute($0) }
            return Array(changed)
        }
        for surface in changed { announce(surface) }
        // An idle agent draws nothing more until its grid changes (its spinner stopped):
        // a frame drawn wrong stays wrong.
    }

    private func probe(_ surface: Int) {
        let (grid, claimed) = lock.withLock { (ptys[surface], claimedSurface == surface) }
        guard let grid else { return }
        DispatchQueue.main.async {
            if claimed { EdgeSwipeProbe.set("macPTY", grid.description) }
            EdgeSwipeProbe.set("macPTY\(surface)", grid.description)
        }
    }

    // MARK: The screen

    /// A full-screen agent's frame laid out at `grid`, as Claude Code draws it: the
    /// transcript's last lines, "Jump to bottom" centered, a rule, the prompt, a rule,
    /// the mode line. A replay places each row; the app writes its lines one after another.
    static func frame(_ grid: Grid, tick: Int, replay: Bool, says: Grid? = nil) -> String {
        let width = grid.columns
        let words = ("I read the sizing code and found why the terminal on the phone drew a narrow grid "
            + "after the tab overview, while the Mac's pane kept the phone's width. The fix keeps the "
            + "phone's memory and CPU.").split(separator: " ")
        var transcript: [String] = []
        var current = "● "
        for word in words {
            if current.count + word.count + 1 > width - 1, current.count > 2 {
                transcript.append(current)
                current = "  "
            }
            current += (current == "● " || current == "  " ? "" : " ") + word
        }
        transcript.append(current)
        let jump = "Jump to bottom (click) ↓"
        let pad = max(0, (width - jump.count) / 2)
        let rule = String(repeating: "─", count: width)
        let spinner = ["·", "✢", "✳", "✶", "✻", "✽"][tick % 6]
        let bottom = [
            String(repeating: " ", count: pad) + "\u{1B}[48;5;238m" + jump + "\u{1B}[0m",
            "",
            "\u{1B}[2m" + rule + "\u{1B}[0m",
            "❯ ",
            "\u{1B}[2m" + rule + "\u{1B}[0m",
            "  \u{1B}[31m▸▸ bypass permissions on\u{1B}[0m (shift+tab to cycle)",
            "\u{1B}[2m\(spinner) laid out at \((says ?? grid).columns)x\((says ?? grid).rows)\u{1B}[0m",
        ]
        var rows = transcript + [""] + bottom
        if rows.count > grid.rows { rows = Array(rows.suffix(grid.rows)) }
        rows = Array(repeating: "", count: grid.rows - rows.count) + rows
        if replay {
            // The daemon's screen, row by row at fixed places.
            var out = "\u{1B}[?1049h\u{1B}[H\u{1B}[2J"
            for (index, row) in rows.enumerated() {
                out += "\u{1B}[\(index + 1);1H" + row + "\u{1B}[K"
            }
            return out + "\u{1B}[\(grid.rows - 3);3H"
        }
        // The app's own frame, as Claude Code writes it: from the top, line after line. A
        // frame wider than the screen wraps and pushes the rows below it down.
        return "\u{1B}[H\u{1B}[2J" + rows.joined(separator: "\r\n") + "\u{1B}[\(grid.rows - 3);3H"
    }

    /// The daemon's replay after a resize: the app's last frame (laid out at `layout`) in the
    /// new grid, cut at its right edge (the alternate screen does not reflow).
    static func replay(_ layout: Grid, in grid: Grid, tick: Int) -> String {
        if shell { return shellLines(grid).joined(separator: "\r\n") + "\u{1B}[\(shellLines(grid).count);3H" }
        return "\u{1B}[?7l" + frame(Grid(columns: layout.columns, rows: grid.rows), tick: tick, replay: true, says: layout) + "\u{1B}[?7h"
    }

    /// `-cmux-mobile-mock-mac-screen shell`: every terminal is a shell at its prompt on the
    /// primary screen, not a full-screen app. Its replay is the daemon's for a short session:
    /// the lines one after another from where the screen starts, then the cursor's own place
    /// on the Mac's screen (the prompt, on the last of them).
    static let shell = UserDefaults.standard.string(forKey: "cmux-mobile-mock-mac-screen") == "shell"

    static func shellLines(_ grid: Grid) -> [String] {
        ["$ echo ready", "ready", "laid out at \(grid)", "$ "]
    }

    static func line(_ object: [String: Any]) -> Data {
        var data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        data.append(0x0A)
        return data
    }
}
#endif
