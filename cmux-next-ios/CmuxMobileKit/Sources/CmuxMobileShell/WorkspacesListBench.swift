// DEBUG and Demo builds only: the Workspaces list bench (~/Development/reports/metal-sidebar/PLAN.md, "Bench contract").
#if os(iOS) && DEBUG
import CmuxMetalListCore
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileWorkspaces
import Darwin
import OSLog
import QuartzCore
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard

/// The Workspaces list under the shared list bench: the fixture's rows (`ListFixture`) go through the app's own
/// data path (`AppStore.replaceWorkspaces` and `updateWorkspaces`, what `WorkspaceSync` calls with a Mac's tree and
/// its row publications; the inbox, grouping and list model the screen builds from the store), and the bench moves
/// the list and measures every display frame: the interval, the main thread's own CPU, blank row slots, memory.
///
/// Launch environment (PLAN.md's names):
/// - `CMUX_LIST_BENCH=open,fling,stream,collapse,drag,pin,insert-remove` (the phases; `still` holds a state for a
///   screenshot: `CMUX_LIST_BENCH_STILL=top|middle|bottom|collapsed|pinned|empty`).
/// - `CMUX_LIST_BENCH_FIXTURES=n50,n500,n5000` (one after another; a run per launch is the clean one: only the
///   first fixture's open mounts the list cold).
/// - `CMUX_LIST_BENCH_RENDERER=old|metal`: which view draws it (`ListBenchSurfaces`; `metal` needs the Metal list
///   on, `CMUX_METAL_LIST=1`, to register itself).
/// - `CMUX_LIST_BENCH_APPEARANCE=light|dark|system` (the window's style; `system` leaves the simulator's), `CMUX_LIST_BENCH_OUT=/path.jsonl` (default
///   Documents/list-bench.jsonl), `CMUX_LIST_BENCH_FLING_SPEED` (pt/s, 6000), `CMUX_LIST_BENCH_FLING_MAX_S`
///   (seconds each way, 60), `CMUX_LIST_BENCH_EXIT_WHEN_DONE=1`, `CMUX_LIST_BENCH_HOST` / `_HOST_LOAD` (the runner's
///   note of the fleet Mac and its load).
///
/// Each phase prints one `LISTBENCH {json}` line (`ListBenchRecord`) to stdout and the log and appends its JSON to
/// the results file; `LISTBENCH-PHASE <name> start|end <uptime>` marks the phases for the screen recording, and
/// `LISTBENCH-DONE` ends the run. The iPhone list has no drag to reorder: `drag` prints `LISTBENCH-SKIP`.
@MainActor
final class WorkspacesListBench: NSObject {
    struct Settings {
        var phases: [String]
        var fixtures: [String]
        var renderer: String
        var appearance: String
        var out: URL
        var flingSpeed: Double
        var flingMaxSeconds: Double
        var still: String?
        var exitsWhenDone: Bool
        var host: [String: String]

        static let allPhases = ["open", "fling", "stream", "collapse", "drag", "pin", "insert-remove"]

        @MainActor init?(environment: [String: String]) {
            guard let list = environment["CMUX_LIST_BENCH"], !list.isEmpty else { return nil }
            let asked = list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            phases = asked == ["all"] ? Self.allPhases : asked
            fixtures = (environment["CMUX_LIST_BENCH_FIXTURES"] ?? "n500").split(separator: ",").map(String.init)
            renderer = environment["CMUX_LIST_BENCH_RENDERER"] ?? "old"
            appearance = environment["CMUX_LIST_BENCH_APPEARANCE"] ?? "dark"
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            out = environment["CMUX_LIST_BENCH_OUT"].map { URL(fileURLWithPath: $0) } ?? documents.appendingPathComponent("list-bench.jsonl")
            flingSpeed = environment["CMUX_LIST_BENCH_FLING_SPEED"].flatMap(Double.init) ?? 6000
            flingMaxSeconds = environment["CMUX_LIST_BENCH_FLING_MAX_S"].flatMap(Double.init) ?? 60
            still = environment["CMUX_LIST_BENCH_STILL"]
            exitsWhenDone = environment["CMUX_LIST_BENCH_EXIT_WHEN_DONE"] == "1"
            var host: [String: String] = [:]
            var machine = utsname()
            uname(&machine)
            let hardware = withUnsafeBytes(of: &machine.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            host["model"] = environment["SIMULATOR_MODEL_IDENTIFIER"] ?? hardware
            host["device"] = environment["SIMULATOR_DEVICE_NAME"] ?? UIDevice.current.name
            host["simulator"] = environment["SIMULATOR_MODEL_IDENTIFIER"] == nil ? "0" : "1"
            host["os"] = "iOS \(UIDevice.current.systemVersion)"
            if let fleet = environment["CMUX_LIST_BENCH_HOST"] { host["fleetHost"] = fleet }
            if let load = environment["CMUX_LIST_BENCH_HOST_LOAD"] { host["hostLoad"] = load }
            self.host = host
        }
    }

    let shell: ShellModel
    private var settings: Settings
    private let log = Logger(subsystem: "dev.cmux.mobile", category: "list-bench")
    private static var running: WorkspacesListBench?

    static func configured(shell: ShellModel, environment: [String: String] = ProcessInfo.processInfo.environment)
        -> WorkspacesListBench? {
        Settings(environment: environment).map { WorkspacesListBench(shell: shell, settings: $0) }
    }

    private init(shell: ShellModel, settings: Settings) {
        self.shell = shell
        self.settings = settings
    }

    func run() async {
        Self.running = self
        applyAppearance()
        let screen = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
        settings.host["refreshHz"] = String(screen?.maximumFramesPerSecond ?? 0)
        // What the app itself runs with: a slot's simulator keeps Reduce Motion and the text size across runs (both
        // were found left on in one), and the script refuses a run whose app reads other than it asked.
        settings.host["reduceMotion"] = UIAccessibility.isReduceMotionEnabled ? "on" : "off"
        settings.host["contentSize"] = UIApplication.shared.preferredContentSizeCategory.rawValue
        mark("LISTBENCH-HOST reduceMotion=\(settings.host["reduceMotion"] ?? "") contentSize=\(settings.host["contentSize"] ?? "") refreshHz=\(settings.host["refreshHz"] ?? "")")
        // The old list's counts and step timings from the start: the open's mount frame is counted too.
        if settings.renderer == "old" { OldWorkspacesBenchSurface.install() }
        mark("run start renderer=\(settings.renderer) fixtures=\(settings.fixtures.joined(separator: ",")) phases=\(settings.phases.joined(separator: ","))")
        startFrames()
        for (index, name) in settings.fixtures.enumerated() {
            guard let fixture = ListFixture.named(name) else {
                mark("LISTBENCH-ERROR unknown fixture \(name)")
                continue
            }
            await runFixture(fixture, first: index == 0)
        }
        stopFrames()
        mark("LISTBENCH-DONE")
        if settings.exitsWhenDone { exit(0) }
    }

    // MARK: The script

    private var fixture = ListFixture.named("empty")!
    private var surface: ListBenchSurface?

    private func runFixture(_ fixture: ListFixture, first: Bool) async {
        self.fixture = fixture
        let store = shell.store
        // Off the list first: the open is the list being asked to show with its rows already in the store.
        shell.tab = .chief
        try? await Task.sleep(for: .milliseconds(600))
        store.workspaces = []
        // A still of the list's middle or end shows the same rows in both lists: the old list holds its whole model
        // (as the Metal list does), not the pages it has loaded, whose end is another row.
        WorkspacesListPages.benchShowsAll = settings.still == "middle" || settings.still == "bottom"
        // This phone's fold of each group as the fixture says (a launch keeps the last run's folds).
        for group in ListBenchRows.groups(fixture).values {
            store.setGroupCollapsed(group.id, on: ListBenchRows.macID, group.isCollapsed)
        }
        let rows = ListBenchRows.workspaces(fixture, now: Date())
        let writeStart = CACurrentMediaTime()
        store.replaceWorkspaces(macID: ListBenchRows.macID, with: rows)
        let writeMs = (CACurrentMediaTime() - writeStart) * 1000
        try? await Task.sleep(for: .seconds(1))
        if let still = settings.still {
            await holdStill(still)
            return
        }
        for phase in settings.phases {
            switch phase {
            case "open": await open(first: first, writeMs: writeMs)
            case "fling": await fling()
            case "stream": await stream()
            case "collapse": await collapse()
            case "pin": await pin()
            case "insert-remove": await insertRemove()
            case "parts": await parts()
            case "select": await select()
            case "drag":
                // No drag to reorder on the iPhone list: rows move only as the Mac's order moves them.
                mark("LISTBENCH-SKIP drag: the iPhone Workspaces list has no drag to reorder")
            default:
                mark("LISTBENCH-ERROR unknown phase \(phase)")
            }
        }
    }

    /// From the tab switch to the first frame with rows on screen, then 2 s of frames and the memory then.
    private func open(first: Bool, writeMs: Double) async {
        if shell.tab == .workspaces {
            shell.tab = .chief
            try? await Task.sleep(for: .milliseconds(600))
        }
        begin("open")
        openStart = CACurrentMediaTime()
        firstRowsAt = nil
        shell.tab = .workspaces
        try? await Task.sleep(for: .seconds(2))
        var extra: [String: Double] = ["storeWriteMs": (writeMs * 100).rounded() / 100, "coldMount": first ? 1 : 0]
        if firstRowsAt == nil { extra["noRows"] = 1 }
        end(extra: extra, ttff: firstRowsAt.map { ($0 - (openStart ?? $0)) * 1000 })
        openStart = nil
    }

    /// 6,000 pt/s from the top to the end, then back to the top, a display tick at a time.
    private func fling() async {
        guard let scroll = await waitForSurface()?.benchScrollView else { return fail("fling", "no scroll view") }
        place(scroll, fraction: 0)
        try? await Task.sleep(for: .milliseconds(500))
        begin("fling")
        ListApplyProbe.shared.codeDrivenScroll = true
        await move(direction: 1)
        await move(direction: -1)
        ListApplyProbe.shared.codeDrivenScroll = false
        end(extra: ["contentHeightPt": Double(scroll.contentSize.height)])
    }

    /// `ListUpdateScript` at 30 ticks a second for 10 s (8 rows a tick, across the whole list), scrolled to the
    /// middle: each tick is one row publication of the Mac (`updateWorkspaces`), as `WorkspaceSync.onRows` lands it.
    private func stream() async {
        guard let surface = await waitForSurface(), let scroll = surface.benchScrollView else { return fail("stream", "no scroll view") }
        _ = await placeByHops(surface, scroll, hops: 4)
        try? await Task.sleep(for: .seconds(1))
        var script = ListUpdateScript(fixture: fixture)
        let store = shell.store
        // The rows as the bench last wrote them: a change finds its row here, not by the store's lookup (a scan
        // of every row, which is the bench's cost and not the app's: a Mac's publication carries the rows).
        var rows = Dictionary(store.workspaces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        begin("stream")
        let start = CACurrentMediaTime()
        var ticks = 0
        var rowsWritten = 0
        var writeMs: [Double] = []
        while ticks < 300 {
            // Paced by the clock (a sleep is the pacing of the load, not a wait on the app).
            let due = start + Double(ticks) / 30
            let wait = due - CACurrentMediaTime()
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            let now = Date()
            let composeStart = Self.threadCPUms()
            var changed: [String: Workspace] = [:]
            for change in script.tick(ticks) {
                let id = ListBenchRows.id(of: change)
                guard var ws = changed[id] ?? rows[id] else { continue }
                ListBenchRows.apply(change, to: &ws, now: now)
                changed[id] = ws
            }
            for (id, ws) in changed { rows[id] = ws }
            ownCpuPending += Self.threadCPUms() - composeStart
            let writeStart = CACurrentMediaTime()
            store.updateWorkspaces(macID: ListBenchRows.macID, rows: Array(changed.values))
            writeMs.append((CACurrentMediaTime() - writeStart) * 1000)
            rowsWritten += changed.count
            ticks += 1
        }
        try? await Task.sleep(for: .milliseconds(200))
        let sorted = writeMs.sorted()
        end(extra: ["ticks": Double(ticks), "rowsWritten": Double(rowsWritten),
                    "storeWriteP50Ms": round2(ListBenchFrameStats.percentile(sorted, 0.5)),
                    "storeWriteMaxMs": round2(sorted.last ?? 0)])
    }

    /// A Mac's changes to one row on screen, as its publication carries them (no transaction), 1.2 s apart: Done, pinned
    /// in its group, unpinned, idle again. The cells animate their own parts (`.animation(_:value:)`): frames of old
    /// against Metal for each (`LISTBENCH-PARTS <change> <row> <time>`). Not in `all`: asked for by name.
    private func parts() async {
        guard let surface = await waitForSurface(), let scroll = surface.benchScrollView else { return fail("parts", "no scroll view") }
        place(scroll, fraction: 0)
        try? await Task.sleep(for: .milliseconds(800))
        let store = shell.store
        let onScreen = surface.benchVisibleRowIDs().compactMap { store.workspace(id: $0) }
        guard let id = ListBenchRows.partsRow(onScreen: onScreen, order: current(excluding: []),
                                              scroll: { surface.benchScrollToRow($0) })
        else { return fail("parts", "no idle row the list shows") }
        if !onScreen.contains(where: { $0.id == id }) { try? await Task.sleep(for: .milliseconds(800)) }
        begin("parts")
        let changes: [(String, (inout Workspace) -> Void)] = [
            ("done", { ListBenchRows.apply(status: .done, unread: 0, to: &$0) }),
            ("pin", { $0.isPinnedInGroup = true }),
            ("unpin", { $0.isPinnedInGroup = false }),
            ("idle", { ListBenchRows.apply(status: .idle, unread: 0, to: &$0) }),
        ]
        for (name, change) in changes {
            guard var ws = store.workspace(id: id) else { break }
            change(&ws)
            mark("LISTBENCH-PARTS \(name) \(id) \(String(format: "%.3f", CACurrentMediaTime()))")
            store.updateWorkspaces(macID: ListBenchRows.macID, rows: [ws])
            try? await Task.sleep(for: .milliseconds(1200))
        }
        end()
    }

    /// Every group in view collapsed, one every 100 ms, then each expanded again, as a tap on its header does
    /// (`creator.setGroupCollapsed` in the app's animation).
    private func collapse() async {
        guard let surface = await waitForSurface(), let scroll = surface.benchScrollView else { return fail("collapse", "no scroll view") }
        // A quarter of the way down the first page, in both lists (a quarter of the content was row 25 of the UIKit
        // list's window and row 1250 of the Metal list's 5000: two groups folded there against ten).
        _ = await placeByHops(surface, scroll, hops: 2)
        try? await Task.sleep(for: .milliseconds(800))
        let store = shell.store
        var seen: Set<String> = []
        var groups: [MacWorkspaceGroup] = []
        for id in surface.benchVisibleRowIDs() {
            guard let group = store.workspace(id: id)?.group, seen.insert(group.id).inserted else { continue }
            groups.append(group)
        }
        guard !groups.isEmpty else { return fail("collapse", "no group in view") }
        begin("collapse")
        for group in groups {
            fold(group, collapsed: !group.isCollapsed)
            try? await Task.sleep(for: .milliseconds(100))
        }
        try? await Task.sleep(for: .milliseconds(400))
        for group in groups.reversed() {
            fold(group, collapsed: group.isCollapsed)
            try? await Task.sleep(for: .milliseconds(100))
        }
        try? await Task.sleep(for: .milliseconds(600))
        end(extra: ["groups": Double(groups.count)])
    }

    private func fold(_ group: MacWorkspaceGroup, collapsed: Bool) {
        let current = shell.store.workspaces.first { $0.group?.id == group.id }?.group ?? group
        withAnimation(theme.motion.smooth.animation.unlessReduceMotion) {
            // The store's write, timed as a step of its frame (the list's own steps run after it).
            ListApplyProbe.shared.phase("ws.store") { shell.creator.setGroupCollapsed(current, on: ListBenchRows.macID, collapsed) }
        }
    }

    /// 10 rows in view pinned, one every 150 ms, then unpinned, as the row menu's Pin does (the phone pins at once,
    /// the Mac is told after).
    private func pin() async {
        guard let surface = await waitForSurface(), let scroll = surface.benchScrollView else { return fail("pin", "no scroll view") }
        place(scroll, fraction: 0)
        try? await Task.sleep(for: .milliseconds(800))
        let store = shell.store
        let targets = surface.benchVisibleRowIDs().compactMap { store.workspace(id: $0) }.filter { !$0.isPinnedAnywhere }.prefix(10)
        guard !targets.isEmpty else { return fail("pin", "no unpinned row in view") }
        begin("pin")
        var direct = 0
        for pinned in [true, false] {
            for target in targets {
                guard let ws = store.workspace(id: target.id) else { continue }
                withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { shell.creator.setPinned(ws, pinned) }
                if store.workspace(id: target.id)?.isPinnedAnywhere != pinned {
                    // A mock Mac that cannot arrange: the Mac's answer, written as its next tree would carry it.
                    direct += 1
                    var next = store.workspaces.filter { $0.macID == ListBenchRows.macID }
                    if let index = next.firstIndex(where: { $0.id == target.id }) {
                        next[index].isPinned = pinned
                        next[index].pinIndex = pinned ? (next.compactMap(\.pinIndex).max() ?? -1) + 1 : nil
                    }
                    withAnimation(theme.motion.smooth.animation.unlessReduceMotion) {
                        store.replaceWorkspaces(macID: ListBenchRows.macID, with: next)
                    }
                }
                try? await Task.sleep(for: .milliseconds(150))
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        end(extra: ["rows": Double(targets.count), "pinsWrittenAsMacTree": Double(direct)])
    }

    /// 20 new workspaces at the top of the Mac's order, one every 100 ms, then each closed again: each one a tree
    /// the Mac publishes (`replaceWorkspaces`), which the list animates as rows coming and going.
    private func insertRemove() async {
        guard let scroll = await waitForSurface()?.benchScrollView else { return fail("insert-remove", "no scroll view") }
        place(scroll, fraction: 0)
        try? await Task.sleep(for: .milliseconds(800))
        let store = shell.store
        begin("insert-remove")
        let base = current(excluding: [])
        var added: [Workspace] = []
        let now = Date()
        for index in 0..<20 {
            // The Mac puts a new workspace first in its order.
            added.insert(ListBenchRows.added(index, now: now), at: 0)
            ListApplyProbe.shared.phase("ws.store") { store.replaceWorkspaces(macID: ListBenchRows.macID, with: added + base) }
            try? await Task.sleep(for: .milliseconds(100))
        }
        try? await Task.sleep(for: .milliseconds(600))
        while !added.isEmpty {
            added.removeFirst()
            ListApplyProbe.shared.phase("ws.store") { store.replaceWorkspaces(macID: ListBenchRows.macID, with: added + base) }
            try? await Task.sleep(for: .milliseconds(100))
        }
        try? await Task.sleep(for: .milliseconds(600))
        end(extra: ["rows": 20])
    }

    /// The Mac's rows in its order, less `excluding`.
    private func current(excluding: Set<String>) -> [Workspace] {
        shell.store.workspaces.filter { $0.macID == ListBenchRows.macID && !excluding.contains($0.id) }
            .sorted { ($0.sidebarIndex ?? 0) < ($1.sidebarIndex ?? 0) }
    }

    /// A state held for a screenshot (the runner shoots it once `LISTBENCH-STILL` prints).
    private func holdStill(_ state: String) async {
        shell.tab = .workspaces
        guard let surface = await waitForSurface(), let scroll = surface.benchScrollView else {
            return fail("still", "no scroll view")
        }
        switch state {
        case "middle": await placeMiddle(surface, scroll)
        case "bottom":
            // The end the list finds once the rows near it are measured: placed again as their heights land.
            for _ in 0..<3 {
                place(scroll, fraction: 1)
                scroll.layoutIfNeeded()
                try? await Task.sleep(for: .milliseconds(300))
            }
        case "collapsed":
            for group in ListBenchRows.groups(fixture).values {
                shell.store.setGroupCollapsed(group.id, on: ListBenchRows.macID, true)
            }
            place(scroll, fraction: 0)
        case "empty":
            shell.store.workspaces = []
        default: place(scroll, fraction: 0)
        }
        try? await Task.sleep(for: .seconds(1.5))
        mark("LISTBENCH-STILL \(state)")
    }

    /// The middle workspace of the Mac's order (or the nearest one a folded group does not hide) at the top, twice:
    /// the second lands where the first's measured rows put it.
    private func placeMiddle(_ surface: ListBenchSurface, _ scroll: UIScrollView) async {
        let rows = current(excluding: [])
        guard let id = await placeRow(surface, near: rows.count / 2) else { return place(scroll, fraction: 0.5) }
        mark("LISTBENCH-STILL-ROW \(id)")
    }

    /// From the top, `hops` times: the middle row in view scrolled to the top; the last such row's id. Both lists show
    /// the same first screen (one model, one layout), so each hop takes them to the same rows. A row index of the
    /// Mac's order (`placeRow`) or a fraction of the content is another row in each: the UIKit list holds a window of
    /// pages, and the first rows it tried were not in it. At c761c8b7 the collapse phase folded other groups in each
    /// list (n500: the UIKit list's headers on screen, animated; the Metal list's above the screen, at once by the
    /// same rule) and the stream phase changed other rows.
    private func placeByHops(_ surface: ListBenchSurface, _ scroll: UIScrollView, hops: Int) async -> String? {
        place(scroll, fraction: 0)
        try? await Task.sleep(for: .milliseconds(300))
        var last: String?
        for _ in 0..<hops {
            let ids = surface.benchVisibleRowIDs()
            guard !ids.isEmpty, surface.benchScrollToRow(ids[ids.count / 2]) else { break }
            try? await Task.sleep(for: .milliseconds(300))
            _ = surface.benchScrollToRow(ids[ids.count / 2])
            last = ids[ids.count / 2]
        }
        mark("LISTBENCH-PLACE \(last ?? "top")")
        return last
    }

    /// The workspace `index` rows down the Mac's order (or the nearest one the list can scroll to) at the top of the
    /// list, placed twice as heights land; its id, nil when none could be. Both lists then show the same rows, where
    /// a fraction of the content is another row in each: the UIKit list holds a window of pages, the Metal list all.
    private func placeRow(_ surface: ListBenchSurface, near index: Int) async -> String? {
        let rows = current(excluding: [])
        guard !rows.isEmpty else { return nil }
        let order = (0..<rows.count).sorted { abs($0 - index) < abs($1 - index) }
        guard let target = order.first(where: { surface.benchScrollToRow(rows[$0].id) }) else { return nil }
        try? await Task.sleep(for: .milliseconds(300))
        _ = surface.benchScrollToRow(rows[target].id)
        return rows[target].id
    }

    // MARK: Moving the list

    private enum Motion {
        case constant(direction: CGFloat, start: CFTimeInterval?, last: CFTimeInterval?)
    }

    private var motion: Motion?
    private var motionDone: CheckedContinuation<Void, Never>?

    private func move(direction: CGFloat) async {
        await withCheckedContinuation { done in
            motion = .constant(direction: direction, start: nil, last: nil)
            motionDone = done
        }
    }

    /// One display tick of the motion: the offset moves by speed x the time since the last tick.
    private func step(_ link: CADisplayLink) {
        guard case let .constant(direction, start, last) = motion, let scroll = surface?.benchScrollView else { return }
        let dt = last.map { link.timestamp - $0 } ?? 0
        let started = start ?? link.timestamp
        let inset = scroll.adjustedContentInset
        let top = -inset.top
        let bottom = max(top, scroll.contentSize.height - scroll.bounds.height + inset.bottom)
        var y = scroll.contentOffset.y + direction * CGFloat(settings.flingSpeed * dt)
        let reached = direction > 0 ? y >= bottom : y <= top
        y = min(max(y, top), bottom)
        scroll.contentOffset.y = y
        let timedOut = link.timestamp - started > settings.flingMaxSeconds
        if reached || timedOut {
            if timedOut { record { $0.counters["flingTimedOut", default: 0] += 1 } }
            motion = nil
            motionDone?.resume()
            motionDone = nil
        } else {
            motion = .constant(direction: direction, start: started, last: link.timestamp)
        }
    }

    func place(_ scroll: UIScrollView, fraction: CGFloat) {
        let inset = scroll.adjustedContentInset
        let top = -inset.top
        let bottom = max(top, scroll.contentSize.height - scroll.bounds.height + inset.bottom)
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: top + (bottom - top) * min(max(fraction, 0), 1)), animated: false)
    }

    // MARK: Per-frame measure

    private struct Ledger {
        var record: ListBenchRecord
        var started: CFTimeInterval
        var intervals: [Double] = []
        var cpu: [Double] = []
        /// Each frame's named steps (`ListApplyProbe.frameSteps`), beside `cpu`.
        var steps: [[String: Double]] = []
        var refresh = 1000.0 / 60
        var blankFrames = 0
        var blankSlots = 0
        var uncoveredFrames = 0
        var memoryMax = 0.0
        var benchMs = 0.0
    }

    private var current: Ledger?
    private var link: CADisplayLink?
    private var lastTimestamp: CFTimeInterval?
    private var lastCpu: Double?
    private var ownCpuLast = 0.0
    /// CPU the bench spent outside the display callback since the last tick (the stream's script): not the app's.
    private var ownCpuPending = 0.0
    private var openStart: CFTimeInterval?
    private var firstRowsAt: CFTimeInterval?

    func begin(_ phase: String) {
        surface = currentSurface()
        _ = countingSurface()?.benchTakeCounters()
        _ = surface?.benchTakePresentedTimes()
        var record = ListBenchRecord(platform: "ios", renderer: settings.renderer, fixture: fixture.name,
                                     appearance: settings.appearance, phase: phase)
        record.host = settings.host
        current = Ledger(record: record, started: CACurrentMediaTime(), memoryMax: Self.footprintMB())
        ListApplyProbe.shared.keepsFrameSteps = true
        _ = ListApplyProbe.shared.takeFrameSteps()
        AppStore.probeStep = { ListApplyProbe.shared.record($0, ms: $1) }  // PROBE (scratch)
        ListApplyProbe.shared.stamps = []
        mark("LISTBENCH-PHASE \(phase) start \(String(format: "%.3f", CACurrentMediaTime()))")
    }

    func end(extra: [String: Double] = [:], ttff: Double? = nil) {
        guard var ledger = current else { return }
        current = nil
        if let stamps = ListApplyProbe.shared.stamps {  // PROBE (scratch)
            ListApplyProbe.shared.stamps = nil
            Self.append(stamps.map { "LBSTAMP \(ledger.record.phase) \($0)" }.joined(separator: "\n") + "\n",
                        to: settings.out.deletingPathExtension().appendingPathExtension("log"))
        }
        let surface = countingSurface()
        let presented = surface?.benchTakePresentedTimes() ?? []
        var intervals = ledger.intervals
        if presented.count > 2 {
            // The renderer knows when its frames were shown: those intervals, not the display link's.
            intervals = zip(presented.dropFirst(), presented).map { ($0 - $1) * 1000 }
            ledger.record.counters["presentedTimes"] = 1
        }
        ListBenchFrameStats(intervals: intervals, cpu: ledger.cpu, refresh: ledger.refresh).fill(&ledger.record)
        for (key, value) in ListBenchFrameSteps.busiest(cpu: ledger.cpu, steps: ledger.steps) { ledger.record.counters[key] = value }
        ledger.record.ttffMs = ttff.map { round2($0) }
        ledger.record.blankFrames = ledger.blankFrames
        ledger.record.memMB = round2(Self.footprintMB())
        ledger.record.counters["memMaxMB"] = round2(max(ledger.memoryMax, ledger.record.memMB ?? 0))
        ledger.record.counters["seconds"] = round2(CACurrentMediaTime() - ledger.started)
        ledger.record.counters["refreshMs"] = round2(ledger.refresh)
        ledger.record.counters["blankSlots"] = Double(ledger.blankSlots)
        ledger.record.counters["uncoveredFrames"] = Double(ledger.uncoveredFrames)
        ledger.record.counters["benchOwnMs"] = round2(ledger.benchMs)
        ledger.record.counters["rows"] = Double(fixture.workspaces.count)
        for (key, value) in surface?.benchTakeCounters() ?? [:] { ledger.record.counters[key] = value }
        for (key, value) in extra { ledger.record.counters[key] = value }
        emit(ledger.record)
        mark("LISTBENCH-PHASE \(ledger.record.phase) end \(String(format: "%.3f", CACurrentMediaTime()))")
    }

    private func record(_ change: (inout ListBenchRecord) -> Void) {
        guard current != nil else { return }
        change(&current!.record)
    }

    func fail(_ phase: String, _ why: String) {
        mark("LISTBENCH-ERROR \(phase): \(why)")
    }

    private func startFrames() {
        let link = CADisplayLink(target: self, selector: #selector(frame(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func stopFrames() {
        link?.invalidate()
        link = nil
    }

    /// Every display tick: the interval since the last, the main thread's CPU since the last tick less what the
    /// bench itself spent in it, the blank slots on screen; then the motion's next step (the "finger": its cost is
    /// the app's, as a real finger's scroll is).
    @objc private func frame(_ link: CADisplayLink) {
        let cpuNow = Self.threadCPUms()
        ListApplyProbe.shared.stamps?.append(String(format: "TICK %.4f ts=%.4f target=%.4f", CACurrentMediaTime(), link.timestamp,
                                                    link.targetTimestamp))  // PROBE (scratch)
        if let lastTimestamp, current != nil {
            let interval = (link.timestamp - lastTimestamp) * 1000
            let cpu = lastCpu.map { max(0, cpuNow - $0 - ownCpuLast - ownCpuPending) } ?? 0
            current!.benchMs += ownCpuPending
            current!.intervals.append(interval)
            current!.cpu.append(cpu)
            current!.steps.append(ListApplyProbe.shared.takeFrameSteps())
            current!.refresh = (link.targetTimestamp - link.timestamp) * 1000
        }
        lastTimestamp = link.timestamp
        lastCpu = cpuNow
        ownCpuPending = 0
        let ownStart = Self.threadCPUms()
        if surface == nil || (openStart != nil && firstRowsAt == nil) { surface = currentSurface() }
        if let surface {
            let slots = surface.benchSlots()
            if current != nil {
                if slots.blank > 0 {
                    current!.blankFrames += 1
                    current!.blankSlots += slots.blank
                }
                if slots.uncoveredPt > 0 { current!.uncoveredFrames += 1 }
                if surface.benchIsAnimating() { current!.record.counters["n.animatingFrames", default: 0] += 1 }
            }
            // The open's first frame with rows: the commit that put them on screen was shown at this tick.
            if openStart != nil, firstRowsAt == nil, slots.slots > slots.blank { firstRowsAt = link.timestamp }
        }
        if current != nil, current!.intervals.count % 30 == 0 {
            current!.memoryMax = max(current!.memoryMax, Self.footprintMB())
        }
        let ownEnd = Self.threadCPUms()
        ownCpuLast = ownEnd - ownStart
        if current != nil { current!.benchMs += ownCpuLast }
        step(link)
    }

    /// The surface whose counters a phase reads: the one on screen, else (old list, not mounted yet) the probe's.
    func countingSurface() -> ListBenchSurface? {
        if let found = surface ?? currentSurface() { return found }
        guard settings.renderer == "old" else { return nil }
        let old: ListBenchSurface = OldWorkspacesBenchSurface.install()
        return old
    }

    private func currentSurface() -> ListBenchSurface? {
        if settings.renderer == "old" { return OldWorkspacesBenchSurface.current() }
        return ListBenchSurfaces.surface("workspaces", renderer: settings.renderer)
    }

    func waitForSurface() async -> ListBenchSurface? {
        for _ in 0..<50 {
            if let found = currentSurface(), found.benchScrollView?.window != nil {
                surface = found
                return found
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    // MARK: Output

    private func emit(_ record: ListBenchRecord) {
        let line = record.line
        print(line)
        log.notice("\(line, privacy: .public)")
        Self.append(String(line.dropFirst("LISTBENCH ".count)) + "\n", to: settings.out)
        Self.append(line + "\n", to: settings.out.deletingPathExtension().appendingPathExtension("log"))
    }

    /// A line for the runner: the log, stdout, and Documents/list-bench.log beside the results (a slot's app has
    /// no stdout the runner can read).
    func mark(_ text: String) {
        log.notice("\(text, privacy: .public)")
        print(text)
        Self.append(text + "\n", to: settings.out.deletingPathExtension().appendingPathExtension("log"))
    }

    private static func append(_ text: String, to url: URL) {
        let data = Data(text.utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }

    private func applyAppearance() {
        let windows = UIApplication.shared.connectedScenes.flatMap { ($0 as? UIWindowScene)?.windows ?? [] }
        // `system`: the simulator's own appearance (a `shots` step shoots each scene in dark and in light), recorded
        // as the windows show it.
        if settings.appearance == "system" {
            settings.appearance = windows.first?.traitCollection.userInterfaceStyle == .dark ? "dark" : "light"
            return
        }
        let style: UIUserInterfaceStyle = settings.appearance == "light" ? .light : .dark
        for scene in UIApplication.shared.connectedScenes {
            for window in (scene as? UIWindowScene)?.windows ?? [] { window.overrideUserInterfaceStyle = style }
        }
    }

    private func round2(_ value: Double) -> Double { (value * 100).rounded() / 100 }

    /// The calling (main) thread's CPU time, ms.
    static func threadCPUms() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
        return Double(time.tv_sec) * 1000 + Double(time.tv_nsec) / 1_000_000
    }

    /// Process footprint (phys_footprint, Xcode's memory gauge), MB.
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }
}

/// Today's Workspaces list (`WorkspacesCollection`) as the bench's surface, from the hooks it already gives
/// `ListApplyProbe`: its scroll view and its row cells with the value each was filled with. It also keeps the
/// list's own counts (cells configured, heights measured, inbox and model builds) and the main-thread ms of its
/// named update steps (`ws.inbox`, `ws.model`, `ws.cell`, `ws.ls.apply`, ...) as the phase's counters.
@MainActor
final class OldWorkspacesBenchSurface: ListBenchSurface {
    private static var shared: OldWorkspacesBenchSurface?
    private var phaseMs: [String: Double] = [:]
    private var phaseMax: [String: Double] = [:]
    private var applies = 0
    private var applyMs = 0.0
    private var applyMax = 0.0

    static func current() -> OldWorkspacesBenchSurface? {
        guard ListApplyProbe.shared.listView["workspaces"]?() is UICollectionView else { return nil }
        return install()
    }

    /// Turns the list's counts and step timings on (once) and gives the surface.
    @discardableResult
    static func install() -> OldWorkspacesBenchSurface {
        if let shared { return shared }
        let made = OldWorkspacesBenchSurface()
        let probe = ListApplyProbe.shared
        probe.tallying = true
        probe.onPhase = { [weak made] name, ms in
            made?.phaseMs[name, default: 0] += ms
            made?.phaseMax[name] = max(made?.phaseMax[name] ?? 0, ms)
        }
        probe.onApplyTime = { [weak made] list, ms in
            guard list == "workspaces", let made else { return }
            made.applies += 1
            made.applyMs += ms
            made.applyMax = max(made.applyMax, ms)
        }
        shared = made
        return made
    }

    private var collectionView: UICollectionView? { ListApplyProbe.shared.listView["workspaces"]?() as? UICollectionView }

    var benchScrollView: UIScrollView? { collectionView }

    /// A visible cell, its content or the list itself has a Core Animation animation in flight (the diffable apply's
    /// slides and fades, a fold, a drop settling).
    func benchIsAnimating() -> Bool {
        guard let view = collectionView else { return false }
        func moving(_ layer: CALayer) -> Bool { !(layer.animationKeys() ?? []).isEmpty }
        if moving(view.layer) { return true }
        return view.visibleCells.contains { moving($0.layer) || moving($0.contentView.layer) }
    }

    func benchScrollToRow(_ workspaceID: String) -> Bool {
        guard let view = collectionView,
              let path = (view.dataSource as? UICollectionViewDiffableDataSource<String, String>)?.indexPath(for: "ws.\(workspaceID)")
        else { return false }
        view.scrollToItem(at: path, at: .top, animated: false)
        view.layoutIfNeeded()
        return true
    }

    func benchVisibleRowIDs() -> [String] {
        guard let view = collectionView else { return [] }
        let byID = Dictionary((ListApplyProbe.shared.shownRows["workspaces"]?() ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return view.visibleCells.sorted { $0.frame.minY < $1.frame.minY }.compactMap { cell -> String? in
            guard let path = view.indexPath(for: cell),
                  let id = (view.dataSource as? UICollectionViewDiffableDataSource<String, String>)?.itemIdentifier(for: path),
                  byID[id] != nil, id.hasPrefix("ws.") else { return nil }
            return String(id.dropFirst(3))
        }
    }

    /// Row cells with no value yet, and any run of 24 pt or more of the viewport no cell covers (the room the
    /// list keeps for pages it has not shown yet, under a fast scroll).
    func benchSlots() -> ListBenchSlots {
        guard let view = collectionView else { return ListBenchSlots(slots: 0, blank: 0) }
        let rows = ListApplyProbe.shared.shownRows["workspaces"]?() ?? []
        var blank = rows.filter { $0.value == nil }.count
        let inset = view.adjustedContentInset
        let top = max(0, view.contentOffset.y + inset.top)
        let bottom = min(view.contentSize.height, view.contentOffset.y + view.bounds.height - inset.bottom)
        var uncovered = 0.0
        if bottom > top {
            var y = top
            for frame in view.visibleCells.filter({ !$0.isHidden && $0.alpha > 0.01 }).map(\.frame).sorted(by: { $0.minY < $1.minY }) {
                if frame.minY - y >= 24 {
                    uncovered += frame.minY - y
                    blank += 1
                }
                y = max(y, frame.maxY)
                if y >= bottom { break }
            }
            if bottom - y >= 24 {
                uncovered += bottom - y
                blank += 1
            }
        }
        return ListBenchSlots(slots: rows.count, blank: blank, uncoveredPt: uncovered)
    }

    func benchTakeCounters() -> [String: Double] {
        var out: [String: Double] = [:]
        for (name, count) in ListApplyProbe.shared.takeCounts() { out["n." + name] = Double(count) }
        for (name, ms) in phaseMs { out["ms." + name] = (ms * 100).rounded() / 100 }
        for (name, ms) in phaseMax { out["msMax." + name] = (ms * 100).rounded() / 100 }
        out["applies"] = Double(applies)
        out["applyMs"] = (applyMs * 100).rounded() / 100
        out["applyMaxMs"] = (applyMax * 100).rounded() / 100
        phaseMs = [:]
        phaseMax = [:]
        applies = 0
        applyMs = 0
        applyMax = 0
        return out
    }
}
#endif
