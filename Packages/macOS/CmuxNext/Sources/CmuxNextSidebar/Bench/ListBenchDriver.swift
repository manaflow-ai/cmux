#if DEBUG || CMUX_BENCH_HOOKS
public import AppKit
public import CmuxMetalListCore
import Foundation
import QuartzCore

/// The Mac list bench (reports/metal-sidebar/PLAN.md, "Bench contract"): loads each fixture into the list under test
/// (``ListBenchSubject``) and runs the phases in each appearance, printing one `LISTBENCH {json}` line per
/// fixture x appearance x phase and appending it to the results file. The same driver measures today's sidebar list
/// (`old`) and the Metal list (`metal`).
///
/// Phases:
/// - `open`: the list shows an empty fixture, then the fixture; TTFF is from that set to the target display time of the
///   first tick at which the viewport shows rows and no blank slot. Frames cover 1.5 s from the set, the set's own
///   frame included; memory is read 2 s later.
/// - `fling`: a constant `flingSpeed` (6,000 pt/s) scroll, top to bottom then back, the offset moved once per
///   display tick by the speed times the tick's interval; each direction stops at the end or after `flingCap` s.
/// - `stream`: `ListUpdateScript` at 30 ticks/s (8 rows a tick) for 10 s, scrolled to the middle; spinners run.
/// - `collapse`: every open group with a header in view folds, one every 100 ms, then opens again the same way.
/// - `drag`: the first grouped row in view is lifted (the lift's frame recorded), the pointer moves to the viewport's
///   bottom edge at 600 pt/s, then holds there while the list autoscrolls (crossing group boundaries) to the end or
///   `dragCap` s, and drops.
/// - `pin`: 10 rows in view are pinned, one every 150 ms, then unpinned the same way.
/// - `insert-remove`: 20 workspaces are added, one every 100 ms, then removed the same way.
/// - `trackpad` (not in `allPhases`): four trackpad flings toward the list's end, sent as the window server sends a
///   trackpad's scroll events, finger then momentum, from main-queue deadlines outside the display link's callback, with
///   the pointer where it rests (`ListBenchTrackpad`).
///
/// Each phase records its frames from its first step to a 0.6 s tail after its last (the animations' landing).
@MainActor
public final class ListBenchDriver {
    public struct Options: Sendable {
        public var phases: [String]
        public var fixtures: [String]
        public var appearances: [String]
        public var out: URL?
        public var flingSpeed: Double = 6_000
        public var flingCap: Double = 10
        public var dragCap: Double = 8
        public var host: [String: String] = [:]

        public static let allPhases = ["open", "fling", "stream", "collapse", "drag", "pin", "insert-remove"]

        public init(phases: [String], fixtures: [String], appearances: [String], out: URL?) {
            (self.phases, self.fixtures, self.appearances, self.out) = (phases, fixtures, appearances, out)
        }

        /// The env switches (PLAN.md): `CMUX_LIST_BENCH` (phases, `all` or a comma list), `CMUX_LIST_BENCH_FIXTURES`,
        /// `CMUX_LIST_BENCH_APPEARANCE` (`light`, `dark` or both), `CMUX_LIST_BENCH_OUT`. Nil when the bench is off.
        public static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Options? {
            guard let raw = environment["CMUX_LIST_BENCH"], !raw.isEmpty, raw != "0" else { return nil }
            func list(_ key: String, _ fallback: [String]) -> [String] {
                let items = (environment[key] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                return items.isEmpty ? fallback : items
            }
            let phases = raw == "1" || raw == "all" ? allPhases : list("CMUX_LIST_BENCH", allPhases)
            var options = Options(phases: phases, fixtures: list("CMUX_LIST_BENCH_FIXTURES", ["n50", "n500", "n5000"]),
                                  appearances: list("CMUX_LIST_BENCH_APPEARANCE", ["light", "dark"]),
                                  out: environment["CMUX_LIST_BENCH_OUT"].map { URL(fileURLWithPath: $0) })
            if let cap = environment["CMUX_LIST_BENCH_FLING_CAP"].flatMap(Double.init) { options.flingCap = cap }
            return options
        }
    }

    private let subject: any ListBenchSubject
    private let options: Options
    private let frames: ListBenchFrames
    private let log = ListBenchLog()
    public private(set) var records: [ListBenchRecord] = []

    public init(subject: any ListBenchSubject, options: Options) {
        self.subject = subject
        self.options = options
        frames = ListBenchFrames(view: subject.hostView)
        frames.subject = subject
    }

    /// `run()`'s records as their `LISTBENCH {json}` lines.
    public func runLines() async -> [String] {
        await run().map(\.line)
    }

    public func run() async -> [ListBenchRecord] {
        frames.start()
        defer { frames.stop() }
        // The window's first frames (and, at launch, the app's own start) settle before anything is measured.
        await frames.idle(2)
        for appearance in options.appearances {
            ListBenchAppearance.begin(appearance)
            // The theme resolver and the scopes repaint before the look is checked and the phases run.
            await frames.idle(1)
            let look = ListBenchAppearance.settle(appearance, view: subject.hostView)
            await mark("look-\(look.route)-\(look.dark ? "dark" : "light")", "-", appearance, "-")
            for name in options.fixtures {
                guard let fixture = ListFixture.named(name) else { continue }
                for phase in options.phases {
                    await run(phase, fixture: fixture, appearance: appearance)
                }
            }
        }
        return records
    }

    private func run(_ phase: String, fixture: ListFixture, appearance: String) async {
        var record = ListBenchRecord(platform: "mac", renderer: subject.renderer, fixture: fixture.name, appearance: appearance, phase: phase)
        record.host = options.host
        // Every phase but `open` starts from the fixture shown and settled, scrolled to the top.
        if phase != "open" {
            subject.load(fixture)
            subject.scrollOffset = 0
            await frames.idle(0.5)
            _ = subject.takeCounters()
        }
        await mark("start", fixture.name, appearance, phase)
        switch phase {
        case "open": await open(fixture, &record)
        case "fling": await fling(&record)
        case "stream": await stream(fixture, &record)
        case "collapse": await collapse(&record)
        case "drag": await drag(&record)
        case "pin": await pin(&record)
        case "insert-remove": await insertRemove(fixture, &record)
        case "spinner": await spinner(&record)
        case "trackpad": await trackpad(&record)
        default: return
        }
        await mark("end", fixture.name, appearance, phase)
        for (key, value) in subject.takeCounters() { record.counters[key] = value }
        record.counters["rows"] = Double(fixture.workspaces.count)
        if record.memMB == nil { record.memMB = ListBenchFrames.footprintMB() }
        records.append(record)
        print(record.line)
        if let out = options.out { await log.append(String(record.line.dropFirst("LISTBENCH ".count)), to: out) }
    }

    // MARK: Phases

    private func open(_ fixture: ListFixture, _ record: inout ListBenchRecord) async {
        subject.load(ListFixture.named("empty") ?? fixture)
        subject.scrollOffset = 0
        await frames.idle(0.5)
        _ = subject.takeCounters()
        let subject = self.subject, frames = self.frames
        // Read in the meter's own time (not the frames' CPU): every visible slot drawn.
        frames.readyCheck = fixture.workspaces.isEmpty ? { true } : { subject.drawnRows() > 0 && subject.blankSlots() == 0 }
        defer { frames.readyCheck = nil }
        // The set runs before the next tick: that tick's interval and CPU hold the load's own frame.
        frames.beginRecording()
        let started = CACurrentMediaTime()
        subject.load(fixture)
        await frames.drive { elapsed, _ in elapsed < 1.5 || (frames.firstReady == nil && elapsed < 10) }
        record.take(frames.endRecording())
        // To the display time of the first frame that showed the rows (the tick's target), not the tick's own.
        record.ttffMs = frames.firstReady.map { max(0, $0 - started) * 1000 }
        await frames.idle(2)
        record.memMB = ListBenchFrames.footprintMB()
    }

    private func fling(_ record: inout ListBenchRecord) async {
        let subject = self.subject, speed = options.flingSpeed, cap = options.flingCap
        var last: CFTimeInterval?
        var downward = true
        var turnedAt = 0.0
        var travelled = 0.0
        frames.beginRecording()
        await frames.drive { elapsed, timestamp in
            let dt = last.map { timestamp - $0 } ?? 0
            last = timestamp
            let bottom = max(0, subject.contentHeight - subject.viewportHeight)
            let delta = speed * dt
            travelled += delta
            if downward {
                subject.scrollOffset = min(bottom, subject.scrollOffset + delta)
                if subject.scrollOffset >= bottom - 0.5 || elapsed - turnedAt >= cap {
                    downward = false
                    turnedAt = elapsed
                }
                return true
            }
            subject.scrollOffset = max(0, subject.scrollOffset - delta)
            return subject.scrollOffset > 0.5 && elapsed - turnedAt < cap
        }
        record.take(frames.endRecording())
        record.counters["travelledPt"] = travelled
    }

    private func trackpad(_ record: inout ListBenchRecord) async {
        guard let window = subject.hostView.window else { return }
        let player = ListBenchTrackpadPlayer(ListBenchTrackpad.script(), window: window)
        let start = subject.scrollOffset
        var doneAt: Double?
        frames.beginRecording()
        player.start()
        await frames.drive { elapsed, _ in
            if player.done, doneAt == nil { doneAt = elapsed }
            return elapsed < 15 && (doneAt.map { elapsed - $0 < 0.6 } ?? true)
        }
        record.take(frames.endRecording())
        record.counters["eventsSent"] = Double(player.sent)
        record.counters["eventsUnrouted"] = Double(player.unrouted)
        record.counters["travelledPt"] = Double(subject.scrollOffset - start)
    }

    private func stream(_ fixture: ListFixture, _ record: inout ListBenchRecord) async {
        subject.scrollOffset = max(0, (subject.contentHeight - subject.viewportHeight) / 2)
        await frames.idle(0.3)
        _ = subject.takeCounters()
        var script = ListUpdateScript(fixture: fixture)
        var sent = 0
        let subject = self.subject
        frames.beginRecording()
        await frames.drive { elapsed, _ in
            while Double(sent) / 30 <= elapsed, elapsed < 10 {
                subject.apply(script.tick(sent))
                sent += 1
            }
            return elapsed < 10.5
        }
        record.take(frames.endRecording())
        record.counters["ticks"] = Double(sent)
    }

    private func collapse(_ record: inout ListBenchRecord) async {
        let groups = subject.visibleGroups()
        var actions: [() -> Void] = groups.map { group in { [subject] in subject.setGroup(group.id, collapsed: !group.collapsed) } }
        actions += groups.reversed().map { group in { [subject] in subject.setGroup(group.id, collapsed: group.collapsed) } }
        await timed(actions, every: 0.1, &record)
        record.counters["groups"] = Double(groups.count)
    }

    private func pin(_ record: inout ListBenchRecord) async {
        let rows = subject.visibleWorkspaces().filter { !$0.pinned }.prefix(10).map(\.id)
        var actions: [() -> Void] = rows.map { id in { [subject] in subject.setPinned(id, pinned: true) } }
        actions += rows.map { id in { [subject] in subject.setPinned(id, pinned: false) } }
        await timed(actions, every: 0.15, &record)
        record.counters["pinned"] = Double(rows.count)
    }

    /// One spinner for a recording (not in `allPhases`; asked for by name): the second row on screen starts working
    /// with every other row on screen idle, spins at rest, is scrolled a viewport past the bottom and back, spins on,
    /// then stops. A test host cannot show it (`Motion.canAnimate` refuses with the display asleep), so a GUI Mac's
    /// recording of both lists is the spinner's evidence: it turns on screen, keeps turning after the scroll, and the
    /// row draws still once it stops.
    private func spinner(_ record: inout ListBenchRecord) async {
        let shown = subject.visibleWorkspaces().map(\.id)
        guard shown.count > 1 else {
            record.counters["spinnerRow"] = 0
            return
        }
        let id = shown[1]
        subject.apply(shown.map { .status(id: $0, .idle) })
        await frames.idle(0.5)
        _ = subject.takeCounters()
        let subject = self.subject
        let away = min(subject.viewportHeight + 200, max(0, subject.contentHeight - subject.viewportHeight))
        // Seconds: spins at rest to 2, out by 2.6, held out to 3.6, back by 4.2, spins to 6.2, then stops; ends at 8.
        func offset(at t: Double) -> CGFloat {
            switch t {
            case ..<2: 0
            case ..<2.6: away * CGFloat((t - 2) / 0.6)
            case ..<3.6: away
            case ..<4.2: away * CGFloat(1 - (t - 3.6) / 0.6)
            default: 0
            }
        }
        var started = false, stopped = false
        frames.beginRecording()
        await frames.drive { elapsed, _ in
            if !started {
                started = true
                subject.apply([.status(id: id, .working)])
            }
            subject.scrollOffset = offset(at: elapsed)
            if elapsed >= 6.2, !stopped {
                stopped = true
                subject.apply([.status(id: id, .idle)])
            }
            return elapsed < 8
        }
        record.take(frames.endRecording())
        record.counters["spinnerRow"] = 1
        record.counters["spinnerAwayPt"] = away
    }

    private func insertRemove(_ fixture: ListFixture, _ record: inout ListBenchRecord) async {
        let anchors = subject.visibleWorkspaces().filter { !$0.pinned }.map(\.id)
        let byID = Dictionary(fixture.workspaces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard let template = fixture.workspaces.first(where: { !$0.pinned }) else { return }
        let added: [(ListFixture.Workspace, String?)] = (0..<20).map { (index: Int) -> (ListFixture.Workspace, String?) in
            let anchor: String? = anchors.isEmpty ? nil : anchors[index % anchors.count]
            // ListFixture's memberwise init is internal to its package: a new row is a copy of a fixture row.
            var workspace: ListFixture.Workspace = template
            workspace.id = "bench-new-\(index)"
            workspace.title = "New workspace \(index + 1)"
            workspace.detail = "main"
            workspace.groupID = anchor.flatMap { byID[$0] }?.groupID
            workspace.pinned = false
            workspace.unread = 0
            workspace.status = index % 4 == 0 ? .working : .idle
            workspace.symbol = "terminal"
            return (workspace, anchor)
        }
        var actions: [() -> Void] = added.map { entry in { [subject] in subject.insert(entry.0, after: entry.1) } }
        actions += added.map { entry in { [subject] in subject.remove(entry.0.id) } }
        await timed(actions, every: 0.1, &record)
    }

    private func drag(_ record: inout ListBenchRecord) async {
        guard let id = subject.visibleWorkspaces().first(where: { !$0.pinned })?.id else {
            record.counters["dragLifted"] = 0
            return
        }
        let subject = self.subject, cap = options.dragCap
        let startOffset = subject.scrollOffset
        var lifted: Bool?
        var y = 0.0
        var heldSince: Double?
        var dropped: Double?
        frames.beginRecording()
        await frames.drive { elapsed, _ in
            // The lift is the first recorded step: its frame (the card, the rows closing up) is measured.
            guard let isLifted = lifted else {
                lifted = subject.dragLift(id)
                return lifted == true
            }
            guard isLifted else { return false }
            if let dropped { return elapsed - dropped < 1.0 }
            let edge = subject.viewportHeight - 4
            if y < edge {
                y = min(edge, 600 * elapsed + 20)
                subject.dragMove(viewportY: y)
                return true
            }
            let held = heldSince ?? elapsed
            heldSince = held
            subject.dragMove(viewportY: edge)
            let atEnd = subject.scrollOffset >= subject.contentHeight - subject.viewportHeight - 0.5
            if atEnd || elapsed - held >= cap {
                subject.dragMove(viewportY: subject.viewportHeight / 2)
                subject.dragDrop()
                dropped = elapsed
            }
            return true
        }
        record.take(frames.endRecording())
        record.counters["dragLifted"] = lifted == true ? 1 : 0
        record.counters["dragScrolledPt"] = subject.scrollOffset - startOffset
        subject.dragFinish()
    }

    /// Runs `actions` one every `interval` s from the first tick, then a 0.6 s tail, recording the frames.
    private func timed(_ actions: [() -> Void], every interval: Double, _ record: inout ListBenchRecord) async {
        var next = 0
        let total = Double(actions.count) * interval + 0.6
        frames.beginRecording()
        await frames.drive { elapsed, _ in
            while next < actions.count, Double(next) * interval <= elapsed {
                self.frames.markAction()
                actions[next]()
                next += 1
            }
            return elapsed < total
        }
        record.take(frames.endRecording())
        record.counters["actions"] = Double(actions.count)
    }

    /// One phase mark beside the results (`ListBenchLog`).
    private func mark(_ event: String, _ fixture: String, _ appearance: String, _ phase: String) async {
        guard let out = options.out else { return }
        let line = String(format: #"{"event":"%@","fixture":"%@","appearance":"%@","phase":"%@","wall":%.3f}"#,
                          event, fixture, appearance, phase, Date().timeIntervalSince1970)
        await log.append(line, to: URL(fileURLWithPath: out.path + ".phases.jsonl"))
    }
}
#endif
