import AppKit
import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

/// The App's half of ONE structural change of a window's sidebar, stage by stage, at 200, 1,500 and 15,000 workspaces
/// (large-session stress, sidebar reload by delta, step S0): what runs on the main thread before the model's set and
/// the list's reload, which `SidebarStructuralSetStageTests` (the Sidebar's tests) splits.
///
/// The change is one member of a group created, then closed, run after run. The window's pass is the window's own
/// (`SidebarBridge.passSections`) under observation tracking, with a row feed whose frame the test runs by hand, as
/// `SidebarRowsPassScalingTests` runs it; the rest of the chain is called as `SidebarBridge.observe` and `show` call
/// it: the feed's fill, the decorations, the seed's merge, `SidebarRows.show` (its compare with the rows shown, the
/// pending edits, the model's set) and the saved snapshot. No list draws here. These are times, so nothing is
/// asserted on them; one line per stage:
///
///     STAGE-SPLIT rows=N stage=<name> us_median=<> rows_walked=<> ... build=<debug|release>
///
/// - `standalone=0`: timed around the real call, in the pass's own order. `total_app_side` is their sum.
/// - `standalone=1`: the stage has no seam, so the same function is called on its own on the same input. Such a stage
///   is a part of the stage `inside=` names; it is never added to the total a second time.
/// - `rows_walked`: what the stage's code reads (`counted=definition`); `na` where that is not known.
/// - `removed_by`: which change already written takes the stage off the main thread's pass: `K`, `G`, `E` (the saved
///   snapshot's conversion off the main thread), `F` (the document sections memo), `#76724`, `#76974`, `none`, or
///   `unknown`. The reason is beside each stage below.
///
/// What the fixture leaves out of the pass: the Chief faces, the lanes' row source, the creates in flight, the space
/// bar and the band's layout (`SidebarBridge.observe` reads them in the same observation), and a sidebar document.
/// `shape=` is what the pass listed, read from its own rows.
///
/// Every run measures 200 workspaces; `CMUX_SIDEBAR_RELOAD_COST=1` adds 1,500 and 15,000, which hold the main thread
/// too long for the shared test pass. Run it alone, and in Release for the numbers that count.
@MainActor @Suite(.serialized, .timeLimit(.minutes(30)))
struct SidebarStructuralPassStageTests {
    typealias Rows = [CmuxNextSidebar.SidebarSection]

    #if DEBUG
    static let build = "debug"
    #else
    static let build = "release"
    #endif
    /// The measured runs, after `warmups` that are thrown away.
    static let runs = 7
    static let warmups = 2
    nonisolated static let sizes: [Int] = ProcessInfo.processInfo.environment["CMUX_SIDEBAR_RELOAD_COST"] == "1" ? [200, 1_500, 15_000] : [200]

    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    static func median(_ values: [UInt64]) -> UInt64 {
        let sorted = values.sorted()
        return sorted.isEmpty ? 0 : sorted[sorted.count / 2]
    }
    /// Nanoseconds as microseconds, one decimal.
    static func us(_ nanoseconds: UInt64) -> String { String(format: "%.1f", Double(nanoseconds) / 1000) }

    /// The home session's workspaces, shaped like the benchmark's large arm: the first quarter loose, the rest
    /// members of personal groups (8 groups, 40 from 10,000 workspaces), and one extra member that comes and goes.
    struct Plan {
        static let extra = "k-extra"
        let keys: [String]
        let groups: Int
        private let group: [String: Int]
        /// The extra member is listed: every change adds it or closes it.
        var hasExtra = false
        var revision: UInt64 = 1

        init(_ n: Int) {
            let keys = (0 ..< n).map { String(format: "k%05d", $0) }
            let groups = n >= 10_000 ? 40 : 8
            let top = max(8, n / 4), each = max(1, (n - top) / groups)
            var group: [String: Int] = [:]
            for (index, key) in keys.enumerated() where index >= top { group[key] = min(groups - 1, (index - top) / each) }
            (self.keys, self.groups, self.group) = (keys, groups, group)
        }

        /// Every key the window may list: the extra one too, so its row needs no change of the window's members.
        var members: [String] { keys + [Self.extra] }
        /// The workspaces the daemon holds now.
        var listed: [String] { hasExtra ? keys + [Self.extra] : keys }
        func groupNumber(_ key: String) -> Int? { key == Self.extra ? groups / 2 : group[key] }
        /// The personal order: the keys, with the extra member in the middle of the middle group.
        var order: [String] {
            guard hasExtra else { return keys }
            let middle = groups / 2
            let mine = keys.indices.filter { group[keys[$0]] == middle }
            var order = keys
            order.insert(Self.extra, at: mine.isEmpty ? keys.count : mine[mine.count / 2])
            return order
        }
    }

    static func tree(_ plan: Plan) -> DaemonTree {
        var tree = DaemonTree(registryID: "s-local", workspaces: plan.listed.enumerated().map { SidebarRowsPassListOnlyTests.workspace($1, index: $0) })
        let ids = (0 ..< plan.groups).map { WorkspaceGroupID(rawValue: "sp-g\($0)") }
        let groups = ids.enumerated().map { WorkspaceGroupSnapshot(id: $1, name: "Group \($0)", index: $0, profile: .defaultProfile) }
        let workspaces = plan.order.enumerated().map { index, key in
            PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: key), index: index,
                              group: plan.groupNumber(key).map { ids[$0] })
        }
        tree.personal = PersonalState(revision: plan.revision, groups: groups, workspaces: workspaces)
        return tree
    }

    /// What `sections` list, in one word for the line.
    static func shape(_ sections: Rows) -> String {
        var top = 0, groups = 0, members = 0, items = 0
        for section in sections {
            for node in section.nodes {
                switch node {
                case .workspace: top += 1
                case let .group(group):
                    groups += 1
                    members += group.workspaces.count
                case .item: items += 1
                }
            }
        }
        return "sections\(sections.count)+top\(top)+groups\(groups)+members\(members)+items\(items)"
    }

    /// The app's services with one connected home session and one window that lists its workspaces
    /// (`SidebarRowsPassScalingTests.Fixture`, with groups).
    @MainActor final class Fixture {
        let services: AppServices
        let state: WindowState
        let feed: SidebarRowFeed
        final class Frames { var work: [@MainActor @Sendable () -> Void] = [] }
        let frames = Frames()
        private(set) var plan: Plan

        init(_ n: Int) throws {
            _ = NSApplication.shared
            let plan = Plan(n)
            self.plan = plan
            services = AppServices(environment: AppEnvironment.current([:]))
            let store = services.machines.local.store
            let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
            store.noteHandshake(identity)
            store.connectionState = .connected(identity)
            store.apply(snapshot: SidebarStructuralPassStageTests.tree(plan))
            let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"pass-stages","workspace_key":"pass-stages-home"}"#.utf8))
            state = WindowState(record: record)
            services.windows.registry.provisional[state.id] = plan.members
            feed = SidebarRowFeed(schedule: { [frames] work in frames.work.append(work) })
        }

        /// The window's structural pass: under observation tracking as the app's stream runs it, or without.
        func pass(tracked: Bool) -> Rows {
            guard tracked else { return SidebarBridge.passSections(services, window: state, feed: feed, rows: feed.rowSource).0 }
            return withObservationTracking {
                SidebarBridge.passSections(services, window: state, feed: feed, rows: feed.rowSource).0
            } onChange: {}
        }

        /// One display frame: the feed's flush.
        func frame() {
            let work = frames.work
            frames.work.removeAll()
            work.forEach { $0() }
        }

        /// The structural change: the extra member joins the middle group, or closes. The daemon's whole tree is
        /// applied again, which is the fixture's way and not the app's (the app gets one event).
        func change() {
            plan.hasExtra.toggle()
            plan.revision += 1
            services.machines.local.store.apply(snapshot: SidebarStructuralPassStageTests.tree(plan))
        }
    }

    /// What a stage's line says besides its time.
    struct Facts {
        /// The measured stage this one is a part of, or where the app runs it.
        var inside: String
        var standalone = true
        var removedBy = "none"
        var extra: [String] = []
    }

    /// The stages of one size, in the order they were first timed.
    @MainActor final class Split {
        private var names: [String] = []
        private var walls: [String: [UInt64]] = [:]
        private var walked: [String: [Int]] = [:]
        private var facts: [String: Facts] = [:]

        /// One run's time of `name`; `keep` false for a warm-up. `facts` are the last run's.
        func add(_ name: String, _ nanoseconds: UInt64, walked rows: Int?, _ facts: Facts, keep: Bool) {
            if self.facts[name] == nil { names.append(name) }
            self.facts[name] = facts
            guard keep else { return }
            walls[name, default: []].append(nanoseconds)
            if let rows { walked[name, default: []].append(rows) }
        }

        @discardableResult
        func time(_ name: String, walked rows: Int?, _ facts: Facts, keep: Bool, _ body: () -> Void) -> UInt64 {
            let start = SidebarStructuralPassStageTests.now()
            body()
            let wall = SidebarStructuralPassStageTests.now() &- start
            add(name, wall, walked: rows, facts, keep: keep)
            return wall
        }

        /// A stage this test could not time, unless it was timed; `facts.extra` says why.
        func note(_ name: String, _ facts: Facts) {
            guard self.facts[name] == nil else { return }
            names.append(name)
            self.facts[name] = facts
        }

        func report(rows: Int, change: String, shape: String) {
            for name in names {
                guard let facts = facts[name] else { continue }
                let times = walls[name] ?? [], read = (walked[name] ?? []).sorted()
                var line: [String] = ["rows=\(rows)", "stage=\(name)"]
                line.append("us_median=" + (times.isEmpty ? "na" : SidebarStructuralPassStageTests.us(SidebarStructuralPassStageTests.median(times))))
                line.append("rows_walked=" + (read.isEmpty ? "na" : "\(read[read.count / 2])"))
                line.append("us_min=" + (times.isEmpty ? "na" : SidebarStructuralPassStageTests.us(times.min() ?? 0)))
                line.append("us_max=" + (times.isEmpty ? "na" : SidebarStructuralPassStageTests.us(times.max() ?? 0)))
                line += ["runs=\(times.count)", "standalone=\(facts.standalone ? 1 : 0)", "inside=\(facts.inside)",
                         "counted=definition", "removed_by=\(facts.removedBy)"]
                line += facts.extra
                line += ["change=\(change)", "shape=\(shape)", "build=\(SidebarStructuralPassStageTests.build)"]
                print("STAGE-SPLIT " + line.joined(separator: " "))
            }
        }
    }

    @Test(arguments: sizes)
    func oneStructuralPassStageByStage(n: Int) throws {
        let fixture = try Fixture(n)
        defer { fixture.feed.reset() }
        // The window's first pass names every row; the second is the steady state.
        for _ in 0 ..< 2 {
            _ = fixture.feed.fill(fixture.pass(tracked: true))
            fixture.frame()
        }
        // What `SidebarBridge` keeps across passes: the model and its one writer, the seed, the decoration cache.
        let model = CmuxNextSidebar.SidebarModel()
        let rows = SidebarRows(model: model, document: { nil })
        // A second model set beside it, to time the set alone on the same input from the same rows.
        let twin = CmuxNextSidebar.SidebarModel()
        var seed = SidebarSeed()
        let undecorated = SidebarDecorationCache(), decorating = SidebarDecorationCache()
        // One decoration no row matches: every row is looked up, none is drawn another way.
        let decorations = ["title:no-row-has-this-title": SidebarRowDecoration(badge: "x")]
        let members = Set(fixture.plan.members)
        let split = Split()
        var shape = "", changedRuns = 0, equalRuns = 0

        for run in 0 ..< Self.warmups + Self.runs {
            let keep = run >= Self.warmups
            // Not a stage of the app: the fixture applies the daemon's whole tree to make the change.
            split.time("fixture.store_apply_snapshot", walked: n, Facts(inside: "fixture_only", standalone: false), keep: keep) {
                fixture.change()
            }

            // MARK: The pass and what shows it, in the app's order.

            // The window's rows pass: the personal order, each workspace's listing, the window's members, the
            // groups, every section and node made again. F (the document sections memo, a design only so far)
            // keeps one of its walks; the pass still names every row.
            _ = SidebarPerfCounters.report(reset: true)
            var named: Rows = []
            let passWall = split.time("rows_pass", walked: n, Facts(inside: "total_app_side", standalone: false, removedBy: "F(part,design_only)"), keep: keep) {
                named = fixture.pass(tracked: true)
            }
            // The row feed's fill: each named row takes its mapped row. I cannot tell whether a change already
            // written removes this walk, so it says `unknown`.
            var filled: Rows = []
            let fillWall = split.time("row_feed_fill", walked: n, Facts(inside: "total_app_side", standalone: false, removedBy: "unknown"), keep: keep) {
                filled = fixture.feed.fill(named)
            }
            // The feed's flush in the frame after: the new row's mapping (#76724 is about which rows map; a
            // structural change maps the rows it adds either way).
            let flushWall = split.time("row_feed_flush", walked: nil, Facts(inside: "total_app_side", standalone: false), keep: keep) {
                fixture.frame()
            }
            let passed = SidebarPerfCounters.report(reset: true)
            // The seed's merge and the connecting labels: two Rust calls of one entry per section, but the merge
            // asks each section for all its workspaces (`section.workspaces`) to learn whether it has any.
            var live: Rows = []
            let mergeWall = split.time("seed_merge", walked: n,
                                       Facts(inside: "total_app_side", standalone: false, extra: ["flattens_every_row_for=has_workspaces"]), keep: keep) {
                let merged = seed.merge(filled, launching: false, failed: [], unloaded: [])
                live = seed.connecting.holdingConnectingLabels(merged)
            }
            // `SidebarRows.show`: the compare with the rows it showed last, the pending edits and creates, the
            // folds, then the model's set. Nothing written removes it; the set is split in the Sidebar's test.
            let before = model.sectionsRevision
            let showWall = split.time("rows_show", walked: n, Facts(inside: "total_app_side", standalone: false, extra: ["includes=model_set"]), keep: keep) {
                rows.show(live, shownAt: nil, creating: (rows: [], home: nil), unlessShown: true, elsewhere: nil)
            }
            if keep, model.sectionsRevision != before { changedRuns += 1 }
            // The saved snapshot: every row converted when a pass changed a row. E moves the conversion off the
            // main thread (the walk stays, on another thread).
            let snapshotWall = split.time("saved_snapshot", walked: n, Facts(inside: "total_app_side", standalone: false, removedBy: "E"), keep: keep) {
                _ = SidebarSnapshot(model)
            }
            let total: UInt64 = passWall + fillWall + flushWall + mergeWall + showWall + snapshotWall
            split.add("total_app_side", total, walked: nil,
                      Facts(inside: "-", standalone: false,
                            extra: ["rows_made=\(passed["rows_made"] ?? 0)", "row_maps=\(passed["row_maps"] ?? 0)", "changed_runs=\(changedRuns)"]),
                      keep: keep)
            shape = Self.shape(live)

            // MARK: Parts with no seam, each on its own on this pass's rows.

            // The decorations: no walk while no row is decorated; with any decoration set, a lookup per row.
            split.time("decoration.none_set", walked: 0, Facts(inside: "rows_show_input"), keep: keep) {
                _ = undecorated.decorated(filled, [:], version: 0)
            }
            split.time("decoration.some_set", walked: n, Facts(inside: "rows_show_input", extra: ["runs_only_with=row_decorations"]), keep: keep) {
                _ = decorating.decorated(filled, decorations, version: 1)
            }
            // The window's members filter, inside the pass: one read of every row, and nothing copied when the
            // window lists them all.
            split.time("membership_filter", walked: n, Facts(inside: "rows_pass"), keep: keep) {
                _ = CmuxNextSidebar.SidebarSection.filter(filled, members: members)
            }
            // The pass again with nothing changed and no observation tracking: the tracking's own cost is
            // `rows_pass` less this.
            var again: Rows = []
            split.time("rows_pass.untracked", walked: n, Facts(inside: "rows_pass"), keep: keep) {
                again = fixture.pass(tracked: false)
            }
            let refilled = fixture.feed.fill(again)
            let remerged = seed.merge(refilled, launching: false, failed: [], unloaded: [])
            let relive = seed.connecting.holdingConnectingLabels(remerged)
            // `SidebarRows.show`'s compare of a pass that lists what the rows show already: every node, each row
            // by its storage when it is the same copy.
            let compareStart = Self.now()
            let same = relive == live
            let compare = Self.now() &- compareStart
            if keep, same { equalRuns += 1 }
            split.add("rows_show.compare", compare, walked: n, Facts(inside: "rows_show", extra: ["equal_runs=\(equalRuns)"]), keep: keep)
            // The pending edits and creates over the live rows, and the folds: none waits here.
            split.time("rows_show.edits_and_pending", walked: nil, Facts(inside: "rows_show", extra: ["pending=0"]), keep: keep) {
                var sections = PendingWorkspaceRow.adding([], to: rows.edits.applying(to: live), home: nil, catchingUp: false)
                rows.edits.applyFolds(to: &sections)
                _ = sections
            }
            // The model's set alone, on a second model that holds the last run's rows.
            split.time("rows_show.model_set", walked: n, Facts(inside: "rows_show"), keep: keep) {
                twin.setSections(live)
            }
            // The document's arrange, inside the model's set once a sidebar document is shown. This fixture starts
            // no document store, so it is timed only if one is there.
            if let drag = fixture.services.sidebarDoc.drag(room: fixture.state.profileID.rawValue), let shown = drag.document?.shown {
                split.time("doc_arrange", walked: n, Facts(inside: "model_set"), keep: keep) {
                    _ = shown.arrange(live, drag: drag)
                }
            }
        }
        split.note("doc_arrange", Facts(inside: "model_set", extra: ["not_timed=the_fixture_shows_no_sidebar_document"]))
        #expect(changedRuns > 0, "rows \(n): no measured pass changed the rows the model shows")
        split.report(rows: n, change: "member_create_or_close", shape: shape)
    }
}
