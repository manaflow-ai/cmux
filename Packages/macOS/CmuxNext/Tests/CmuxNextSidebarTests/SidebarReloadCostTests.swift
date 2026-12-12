import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

/// What ONE reload of the sidebar list costs today, by the kind of change that asked for it, at 200, 1,500 and 15,000
/// workspaces (large-session stress, sidebar reload by delta, step S0: the "before").
///
/// These are times, so nothing is asserted on them. Each kind prints two lines:
///
/// - `RELOAD-COST`: the wall time around the model's set and `renderNow()` (median, least and most of `runs` after
///   `warmups`), the reload's own parts as the list timed them (`reload_caches_ns`, `reload_options_ns`,
///   `reload_layout_ns`, `reload_apply_ns` of `SidebarPerfCounters`, each a median), and the rows it read.
/// - `RELOAD-COST-MORE`: the thread's CPU time, the set and the render apart, the whole reload as the list timed it
///   (`reload_ns`), and why the reload was full (`reload_full@<reason>`, summed over the measured runs).
///
/// A counter this build does not have prints `na`.
///
/// The fixture is shaped like the benchmark's large arm (`shape=`): three workspaces of four are members of groups
/// (8 groups, 40 at 15,000), one of four is a top-level row, half of those before the groups and half after. Each set
/// hands the model every array made again with each unchanged row a copy of the last set's, as the App's pass does.
///
/// Every run measures 200 workspaces, so the code stays compiled and run; `CMUX_SIDEBAR_RELOAD_COST=1` adds 1,500 and
/// 15,000, which hold the main thread for minutes in a Debug build and so stay out of the shared test pass. Run it
/// alone, and in Release for the numbers that count (`build=`): the counters are the process's, so another suite's
/// list drawing at the same time adds to them.
@MainActor @Suite(.serialized, .timeLimit(.minutes(30)))
struct SidebarReloadCostTests {
    #if DEBUG
    static let build = "debug"
    #else
    static let build = "release"
    #endif
    /// The measured runs of each kind, after `warmups` that are thrown away.
    static let runs = 7
    static let warmups = 2
    /// The workspaces of each measured list (`CMUX_SIDEBAR_RELOAD_COST=1` for the large ones).
    nonisolated static let sizes: [Int] = ProcessInfo.processInfo.environment["CMUX_SIDEBAR_RELOAD_COST"] == "1" ? [200, 1_500, 15_000] : [200]
    static let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)

    static func workspace(_ name: String) -> SidebarWorkspace {
        SidebarWorkspace(id: WorkspaceID("rc-\(name)"), title: "workspace \(name)")
    }

    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    /// The calling thread's CPU time, nanoseconds.
    static func cpu() -> UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }
    static func median(_ values: [UInt64]) -> UInt64 {
        let sorted = values.sorted()
        return sorted.isEmpty ? 0 : sorted[sorted.count / 2]
    }
    /// Nanoseconds as microseconds, one decimal.
    static func us(_ nanoseconds: UInt64) -> String { String(format: "%.1f", Double(nanoseconds) / 1000) }

    /// The rows one machine lists: top-level rows, then the groups, then more top-level rows.
    struct Fixture {
        var head: [SidebarWorkspace]
        var groups: [SidebarGroup]
        var tail: [SidebarWorkspace]
        let shape: String
        private var made = 0

        init(rows: Int) {
            let top = max(8, rows / 4), groupCount = rows >= 10_000 ? 40 : 8
            let members = max(groupCount, rows - top), each = members / groupCount
            head = (0 ..< top / 2).map { SidebarReloadCostTests.workspace("t\($0)") }
            tail = (top / 2 ..< top).map { SidebarReloadCostTests.workspace("t\($0)") }
            groups = (0 ..< groupCount).map { g in
                let count = g == groupCount - 1 ? members - each * (groupCount - 1) : each
                let listed = (0 ..< count).map { SidebarReloadCostTests.workspace("g\(g)-\($0)") }
                return SidebarGroup(id: GroupID("rc-g\(g)"), name: "Group \(g)", color: .green, workspaces: listed)
            }
            shape = "top\(top)+groups\(groupCount)x\(each)"
        }

        /// The workspaces listed now.
        var count: Int { head.count + tail.count + groups.reduce(0) { $0 + $1.workspaces.count } }
        /// The top-level nodes listed now (rows and group headers).
        var topLevel: Int { head.count + groups.count + tail.count }

        /// A workspace no set listed yet.
        mutating func fresh(_ name: String) -> SidebarWorkspace {
            made += 1
            return SidebarReloadCostTests.workspace("\(name)\(made)")
        }

        /// The sections as one pass hands them to the model: every array made again, each row a copy of the row the
        /// fixture holds (so an unchanged row is the stored row's copy, as a row from the App's feed is).
        func sections() -> [SidebarSection] {
            var nodes: [SidebarNode] = []
            nodes.reserveCapacity(topLevel)
            for row in head { nodes.append(.workspace(row)) }
            for var group in groups {
                group.workspaces = group.workspaces.map { $0 }
                nodes.append(.group(group))
            }
            for row in tail { nodes.append(.workspace(row)) }
            return [SidebarSection(kind: .machine(SidebarReloadCostTests.machine), nodes: nodes)]
        }
    }

    /// One measured change: its times, and what the counters read over it.
    struct Sample {
        var wall: UInt64 = 0, cpu: UInt64 = 0, setWall: UInt64 = 0, showWall: UInt64 = 0
        var report: [String: Int] = [:]
        /// The list held the change (the pointer was over the rows); it was released inside the measured time.
        var held = false
    }

    /// A sidebar in a window, showing `fixture`.
    @MainActor final class Rig {
        let model: SidebarModel
        let sidebar: SidebarView
        let window: NSWindow
        /// The list's first show: every row laid out because nothing is shown yet.
        let first: Sample

        init(_ fixture: Fixture) {
            _ = NSApplication.shared
            let model = SidebarModel(sections: fixture.sections(), activeWorkspaceID: fixture.head.first?.id)
            let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 260, height: 900), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            _ = SidebarPerfCounters.report(reset: true)
            let wallStart = SidebarReloadCostTests.now(), cpuStart = SidebarReloadCostTests.cpu()
            let sidebar = SidebarView(model: model, design: DesignSettings())
            window.contentView = sidebar
            sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 900)
            window.orderFrontRegardless()
            sidebar.renderNow()
            sidebar.layoutSubtreeIfNeeded()
            let wall = SidebarReloadCostTests.now() &- wallStart, cpu = SidebarReloadCostTests.cpu() &- cpuStart
            first = Sample(wall: wall, cpu: cpu, setWall: 0, showWall: wall, report: SidebarPerfCounters.report(reset: true), held: false)
            (self.model, self.sidebar, self.window) = (model, sidebar, window)
        }

        /// The list shows the model as it is: nothing waits for the next measured change.
        func settle() {
            sidebar.renderNow()
            if sidebar.list.holdsModelChange { sidebar.list.releaseHeldModelChange() }
        }

        func close() { window.close() }
    }

    /// `change` and then the render that shows it (`renderNow()`, or with `reloadsAlone` the list's reload called
    /// directly: a render of an unchanged model reloads nothing), timed, with the counters read over both.
    static func sample(_ rig: Rig, reloadsAlone: Bool, change: () -> Void) -> Sample {
        var sample = Sample()
        _ = SidebarPerfCounters.report(reset: true)
        let wallStart = now(), cpuStart = cpu()
        change()
        let middle = now()
        if reloadsAlone { rig.sidebar.list.reload(animated: false, fromModel: true) } else { rig.sidebar.renderNow() }
        if rig.sidebar.list.holdsModelChange {
            sample.held = true
            rig.sidebar.list.releaseHeldModelChange()
        }
        let end = now()
        sample.cpu = cpu() &- cpuStart
        sample.report = SidebarPerfCounters.report(reset: true)
        sample.wall = end &- wallStart
        sample.setWall = middle &- wallStart
        sample.showWall = end &- middle
        return sample
    }

    /// The two lines of one kind.
    static func lines(rows: Int, kind: String, fixture: Fixture, _ samples: [Sample]) {
        func middle(_ key: String) -> UInt64? {
            guard !samples.isEmpty, !samples.contains(where: { $0.report[key] == nil }) else { return nil }
            return median(samples.map { UInt64(max(0, $0.report[key] ?? 0)) })
        }
        func counted(_ key: String) -> String { middle(key).map { "\($0)" } ?? "na" }
        func micros(_ key: String) -> String { middle(key).map { us($0) } ?? "na" }
        var reasons: [String: Int] = [:]
        for sample in samples {
            for (key, value) in sample.report where key.hasPrefix("reload_full@") {
                reasons[String(key.dropFirst("reload_full@".count)), default: 0] += value
            }
        }
        let why = reasons.isEmpty ? "none" : reasons.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ",")
        let walls = samples.map(\.wall)
        let main: [String] = [
            "rows=\(rows)", "kind=\(kind)", "runs=\(samples.count)",
            "us_median=\(us(median(walls)))", "us_min=\(us(walls.min() ?? 0))", "us_max=\(us(walls.max() ?? 0))",
            "caches_us=\(micros("reload_caches_ns"))", "options_us=\(micros("reload_options_ns"))",
            "layout_us=\(micros("reload_layout_ns"))", "apply_us=\(micros("reload_apply_ns"))",
            "layout_rows=\(counted("layout_rows"))", "row_cache_rows=\(counted("row_cache_rows"))",
            "ffi_calls=\(counted("ffi_calls"))", "shape=\(fixture.shape)", "build=\(build)",
        ]
        print("RELOAD-COST " + main.joined(separator: " "))
        let more: [String] = [
            "rows=\(rows)", "kind=\(kind)", "listed=\(fixture.count)",
            "cpu_us_median=\(us(median(samples.map(\.cpu))))", "set_us=\(us(median(samples.map(\.setWall))))",
            "show_us=\(us(median(samples.map(\.showWall))))", "reload_us=\(micros("reload_ns"))",
            "reason_us=\(micros("reload_reason_ns"))", "main_us=\(micros("main_ns"))",
            "list_reloads=\(counted("list_reloads"))", "list_reloads_full=\(counted("list_reloads_full"))",
            "reasons=\(why)", "section_sets=\(counted("section_sets"))", "rows_walked=\(counted("rows_walked"))",
            "group_folds=\(counted("group_folds"))", "layout_seeds=\(counted("layout_seeds"))",
            "layout_rows_sent=\(counted("layout_rows_sent"))", "row_contents_made=\(counted("row_contents_made"))",
            "row_configures=\(counted("row_configures"))", "row_frames=\(counted("row_frames"))",
            "held=\(samples.filter(\.held).count)", "build=\(build)",
        ]
        print("RELOAD-COST-MORE " + more.joined(separator: " "))
    }

    /// One reload for each kind of change, the list showing the model before each.
    @Test(arguments: sizes)
    func oneReloadByKindOfChange(rows: Int) {
        var fixture = Fixture(rows: rows)
        #expect(fixture.count == rows, "the fixture lists \(fixture.count) workspaces, not \(rows)")
        let rig = Rig(fixture)
        defer { rig.close() }
        let model = rig.model
        Self.lines(rows: rows, kind: "first_show", fixture: fixture, [rig.first])

        // `prepare` (not timed) makes the change in the fixture; `change` (timed) hands it to the model. The list shows
        // the model before each run, so the measured reload is the one this change asks for.
        func measure(_ kind: String, reloadsAlone: Bool = false, prepare: () -> Void = {}, _ change: () -> Void) {
            var samples: [Sample] = []
            for run in 0 ..< Self.warmups + Self.runs {
                prepare()
                rig.settle()
                let sample = Self.sample(rig, reloadsAlone: reloadsAlone, change: change)
                if run >= Self.warmups { samples.append(sample) }
            }
            Self.lines(rows: rows, kind: kind, fixture: fixture, samples)
        }

        let g = fixture.groups.count / 2
        var next: [SidebarSection] = []
        var changed: SidebarWorkspace?

        // A reload nothing asked for: every row laid out again, no row different.
        measure("full_nochange", reloadsAlone: true) {}

        // A row whose new content makes it taller, then shorter again (its status block): a top-level row in view,
        // then a member of the middle group. `patchWorkspaces` tells the list, which reloads in the same call.
        let status = SidebarWorkspaceStatus(entries: [.init(key: "build", text: "Building")], progressLabel: "412 of 900 targets")
        let topRow = fixture.head[1].id, memberRow = fixture.groups[g].workspaces[1].id
        measure("height_change_top", prepare: {
            changed = nil
            guard let at = fixture.head.firstIndex(where: { $0.id == topRow }) else { return }
            var row = fixture.head[at]
            row.reported = row.reported == nil ? status : nil
            fixture.head[at] = row
            changed = row
            next = fixture.sections()
        }) {
            guard let changed else { return }
            if !model.patchWorkspaces([changed]) { model.setSections(next) }
        }
        measure("height_change_member", prepare: {
            changed = nil
            guard let at = fixture.groups[g].workspaces.firstIndex(where: { $0.id == memberRow }) else { return }
            var row = fixture.groups[g].workspaces[at]
            row.reported = row.reported == nil ? status : nil
            fixture.groups[g].workspaces[at] = row
            changed = row
            next = fixture.sections()
        }) {
            guard let changed else { return }
            if !model.patchWorkspaces([changed]) { model.setSections(next) }
        }

        // A member of the middle group: moved to the top of its group (a notification's move), created, closed.
        measure("member_move_top", prepare: {
            let mid = fixture.groups[g].workspaces.count / 2
            let row = fixture.groups[g].workspaces.remove(at: mid)
            fixture.groups[g].workspaces.insert(row, at: 0)
            next = fixture.sections()
        }) { model.setSections(next) }
        measure("member_create", prepare: {
            let row = fixture.fresh("member")
            let mid = fixture.groups[g].workspaces.count / 2
            fixture.groups[g].workspaces.insert(row, at: mid)
            next = fixture.sections()
        }) { model.setSections(next) }
        measure("member_close", prepare: {
            let mid = fixture.groups[g].workspaces.count / 2
            fixture.groups[g].workspaces.remove(at: mid)
            next = fixture.sections()
        }) { model.setSections(next) }

        // A top-level row before the groups: created, closed, moved five places, moved to the top.
        measure("top_create", prepare: {
            let row = fixture.fresh("top")
            let mid = fixture.head.count / 2
            fixture.head.insert(row, at: mid)
            next = fixture.sections()
        }) { model.setSections(next) }
        measure("top_close", prepare: {
            let mid = fixture.head.count / 2
            fixture.head.remove(at: mid)
            next = fixture.sections()
        }) { model.setSections(next) }
        measure("top_move", prepare: {
            let mid = fixture.head.count / 2
            let row = fixture.head.remove(at: mid)
            let place = min(fixture.head.count, mid + 5)
            fixture.head.insert(row, at: place)
            next = fixture.sections()
        }) { model.setSections(next) }
        measure("top_move_top", prepare: {
            let mid = fixture.head.count / 2
            let row = fixture.head.remove(at: mid)
            fixture.head.insert(row, at: 0)
            next = fixture.sections()
        }) { model.setSections(next) }

        // Three sets before one render: a top-level create, a member create, a close after the groups.
        var steps: [[SidebarSection]] = []
        measure("three_sets_one_render", prepare: {
            steps = []
            let top = fixture.fresh("top")
            let member = fixture.fresh("member")
            let topPlace = fixture.head.count / 2, memberPlace = fixture.groups[g].workspaces.count / 2
            fixture.head.insert(top, at: topPlace)
            steps.append(fixture.sections())
            fixture.groups[g].workspaces.insert(member, at: memberPlace)
            steps.append(fixture.sections())
            if fixture.tail.count > 2 { fixture.tail.removeLast() }
            steps.append(fixture.sections())
        }) {
            for step in steps { model.setSections(step) }
        }

        // A set, then another row's content patched before the render (an agent's unread count beside a move): the
        // patch moves the content revision the set's record was made at.
        var unread = 0
        measure("member_move_then_patch", prepare: {
            let mid = fixture.groups[g].workspaces.count / 2
            let row = fixture.groups[g].workspaces.remove(at: mid)
            fixture.groups[g].workspaces.insert(row, at: 0)
            next = fixture.sections()
            unread += 1
            fixture.tail[0].unread = .count(unread)
            changed = fixture.tail[0]
        }) {
            model.setSections(next)
            if let changed { _ = model.patchWorkspaces([changed]) }
        }
        measure("top_move_top_then_patch", prepare: {
            let mid = fixture.head.count / 2
            let row = fixture.head.remove(at: mid)
            fixture.head.insert(row, at: 0)
            next = fixture.sections()
            unread += 1
            fixture.tail[0].unread = .count(unread)
            changed = fixture.tail[0]
        }) {
            model.setSections(next)
            if let changed { _ = model.patchWorkspaces([changed]) }
        }

        // The middle group folded, then opened: the model tells the list in the same call (`onGroupFolded`), no
        // structural set. The fixture's group stays open, as the model's does after the last run.
        let folded = fixture.groups[g].id
        measure("group_fold", prepare: { _ = model.setGroupCollapsed(folded, false) }) { _ = model.setGroupCollapsed(folded, true) }
        measure("group_unfold", prepare: { _ = model.setGroupCollapsed(folded, true) }) { _ = model.setGroupCollapsed(folded, false) }
    }

    /// The parts of a full reload, each called on its own on a list that shows the fixture (`standalone=1`): a
    /// cross-check of the list's own part timers, and the only time of the walk that lists each workspace once.
    /// The apply comes last: called outside a reload it leaves the list without a splice base.
    @Test(arguments: sizes)
    func theFullReloadsPartsEachOnItsOwn(rows: Int) {
        let fixture = Fixture(rows: rows)
        let rig = Rig(fixture)
        defer { rig.close() }
        let list = rig.sidebar.list
        func part(_ name: String, _ body: () -> Void) {
            var walls: [UInt64] = []
            for run in 0 ..< Self.warmups + Self.runs {
                let start = Self.now()
                body()
                let wall = Self.now() &- start
                if run >= Self.warmups { walls.append(wall) }
            }
            let line: [String] = [
                "rows=\(rows)", "part=\(name)", "runs=\(walls.count)", "us_median=\(Self.us(Self.median(walls)))",
                "us_min=\(Self.us(walls.min() ?? 0))", "us_max=\(Self.us(walls.max() ?? 0))", "standalone=1",
                "shape=\(fixture.shape)", "build=\(Self.build)",
            ]
            print("RELOAD-PART " + line.joined(separator: " "))
        }
        part("caches") { list.rebuildRowCaches() }
        var options = list.options(includeGap: true)
        part("options") { options = list.options(includeGap: true) }
        // Twice per full reload: once for the row caches, once for the layout.
        part("listing_each_workspace_once") { _ = SidebarLayout.listingEachWorkspaceOnce(list.listSections) }
        var layout = SidebarLayout.make(sections: list.listSections, metrics: list.metrics, options: options)
        part("layout") { layout = SidebarLayout.make(sections: list.listSections, metrics: list.metrics, options: options) }
        part("apply") { list.applyKeepingViewport(layout, animated: false) }
    }
}
