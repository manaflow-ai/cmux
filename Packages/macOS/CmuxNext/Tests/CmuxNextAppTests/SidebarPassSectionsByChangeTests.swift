import AppKit
import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
@testable import CmuxNextSidebar
import Foundation
import Testing

/// What the window's rows pass builds again for ONE row's change in the sidebar document (large-session stress,
/// `sidebar-reload-delta/live-sections-by-change`).
///
/// The pass (`SidebarBridge.passSections` -> `liveSections`) maps the document's machine nodes to the list's sections:
/// one per group, and one per run of loose rows. A change the document makes to one row (a member moved to the top of
/// its group, which is what a finished turn does to its chat; a member archived) changes one group. The pass builds
/// that one section again, or none: it named every row of every section for any change, whatever the size, until the
/// mapping kept the sections whose members stand (`SidebarKeptSections`, on with the reload-delta switch; the fixture
/// turns it on for its own face buffers and document, whatever the environment says).
///
/// Counted by what the pass asks of its row source, with no counter in the app: each row the pass names is one call,
/// and a section is built again when the pass names a row of it. One line per size and change:
///
///     PASS-SECTIONS rows=N change=<name> sections=<all> rebuilt=<built again> rows_named=<> row_maps=<> ... pass_us=<> build=<>
///
/// `row_maps`, `row_maps_unchanged` and `row_flushes` are the row feed's own counters over the pass, its fill and one
/// frame: the rows whose content the feed made again. `pass_us` is one pass under observation tracking, for looking
/// at, never asserted.
///
/// The second test counts what a pass with NO change reads under observation (`PASS-OBSERVED`): the app runs the pass
/// inside one tracking (`SidebarSameTurn`), so each observable value the pass reads is one registration that pass
/// makes and one the next change cancels, on the main thread, whether or not the value matters to the change. The
/// pass asks a table for each workspace's key and resource id (`SidebarRowIdentities`), which observes each workspace
/// apart and moves one counter when one of them really changes; the same test changes a key and a resource id for
/// good and expects the pass woken.
///
/// The third test runs a list of changes and, after each, compares what the keeping pass lists with what a pass that
/// keeps nothing lists (a new feed, face buffers that keep no section, no table): `PASS-EQUIVALENT`.
///
/// The fixture: one connected home session with N workspaces, a sidebar document that places the first quarter loose
/// and the rest in 8 groups, and one window that lists them all. The default space follows the session, so the
/// space rule runs for every workspace and reads its key (with no rule at all the pass reads no key). The document's
/// remote never answers a change, so a change stays applied as the app's own pending change for the whole test, and
/// `show(live:)` is called by hand where the app's follow calls it.
@MainActor @Suite(.serialized, .timeLimit(.minutes(20)))
struct SidebarPassSectionsByChangeTests {
    static let session = "s-local"
    static let section = "sec_m_s-local"
    nonisolated static let sizes = [200, 1_500]

    #if DEBUG
    static let build = "debug"
    #else
    static let build = "release"
    #endif

    /// The first quarter of the keys loose, the rest in `groups` groups of equal size (the last takes the rest).
    struct Plan {
        let keys: [String]
        let groups = 8
        let top: Int
        let each: Int
        /// Each grouped key's group.
        private let groupOf: [String: Int]

        init(_ n: Int) {
            let keys = (0 ..< n).map { String(format: "k%05d", $0) }
            let top = max(8, n / 4), each = max(1, (n - top) / 8)
            var groupOf: [String: Int] = [:]
            for (index, key) in keys.enumerated() where index >= top { groupOf[key] = min(7, (index - top) / each) }
            self.keys = keys
            self.top = top
            self.each = each
            self.groupOf = groupOf
        }

        /// The group of `key`; nil: a loose row.
        func group(of key: String) -> Int? { groupOf[key] }
        func members(of group: Int) -> [String] { keys.filter { groupOf[$0] == group } }
        /// The section a key lists in: its group, or -1 for the run of loose rows.
        func sectionNumber(of key: String) -> Int { groupOf[key] ?? -1 }
        /// Every section the document lists: the loose run and the groups.
        var sections: Int { groups + 1 }
    }

    static func order(_ index: Int) -> String { "k" + String(format: "%06d", index) }

    /// The document: the loose rows first, then the groups, each with its members.
    static func document(_ plan: Plan) throws -> Data {
        var items: [[String: Any]] = (0 ..< plan.groups).map { group in
            ["id": "g_\(group)", "section": section, "order": order(plan.keys.count + group), "body": ["type": "group", "name": "Group \(group)"]]
        }
        for (index, key) in plan.keys.enumerated() {
            var item: [String: Any] = ["id": "w_\(key)", "section": section, "order": order(index),
                                       "body": ["type": "workspace", "ref": ["session_id": session, "workspace_id": key]]]
            if let group = plan.group(of: key) { item["parent"] = "g_\(group)" }
            items.append(item)
        }
        return try JSONSerialization.data(withJSONObject: [
            "revision": "1",
            "sections": [["id": section, "kind": ["type": "machine", "session_id": session]]],
            "items": items,
        ])
    }

    static func tree(_ plan: Plan) -> DaemonTree {
        var tree = DaemonTree(registryID: session, workspaces: plan.keys.enumerated().map { index, key in
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(index + 1)), key: WorkspaceKey(rawValue: key),
                              resourceID: ResourceID(rawValue: key), name: key)
        })
        let space = ProfileSnapshot(id: .defaultProfile, name: "Default", follows: [session])
        tree.personal = PersonalState(sessions: [SessionRecord(id: session)], profiles: [space], workspaces: plan.keys.enumerated().map { index, key in
            PersonalWorkspace(sessionID: session, workspaceKey: WorkspaceKey(rawValue: key), index: index)
        })
        return tree
    }

    /// The rows a pass named, in order.
    final class Named { var keys: [String] = [] }

    /// Set by a tracking's change callback: it runs inside the write, on whatever thread writes.
    nonisolated final class Woke: @unchecked Sendable { var value = false }

    /// One observable value of a workspace's model, and a write that changes it and puts it back: the first of the two
    /// writes wakes every tracking that read that value of that workspace.
    static let probes: [(name: String, write: @MainActor (WorkspaceModel) -> Void)] = [
        ("key", { model in
            let old = model.key
            model.key = WorkspaceKey(rawValue: "pass-sections-probe")
            model.key = old
        }),
        ("resource_id", { model in
            let old = model.resourceID
            model.resourceID = ResourceID(rawValue: "pass-sections-probe")
            model.resourceID = old
        }),
        ("name", { model in
            let old = model.name
            model.name = old + "~"
            model.name = old
        }),
        ("title", { model in
            let old = model.title
            model.title = (old ?? "") + "~"
            model.title = old
        }),
        ("pinned", { model in
            model.pinned.toggle()
            model.pinned.toggle()
        }),
    ]

    @MainActor final class Fixture {
        let services: AppServices
        let state: WindowState
        let feed: SidebarRowFeed
        let document: SidebarDocStore
        let plan: Plan
        final class Frames { var work: [@MainActor @Sendable () -> Void] = [] }
        /// The feed's flushes (a display frame), and the identity table's own turns.
        let frames = Frames(), turns = Frames()
        let named = Named()
        /// The window's face buffers: the pass keeps its sections on them when `keeps`.
        let faces = SidebarFaceBatch()

        /// `keeps`: the pass keeps the sections that stand and asks the identity table (the switch on); false: neither.
        init(_ n: Int, keeps: Bool = true) async throws {
            _ = NSApplication.shared
            let plan = Plan(n)
            let services = AppServices(environment: AppEnvironment.current([:]))
            // The layout's first read starts the app's own document store; the fixture's replaces it after.
            _ = services.sidebarLayout
            let store = services.machines.local.store
            let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
            store.noteHandshake(identity)
            store.connectionState = .connected(identity)
            store.apply(snapshot: SidebarPassSectionsByChangeTests.tree(plan))
            let data = try SidebarPassSectionsByChangeTests.document(plan)
            let document = SidebarDocStore(remote: SidebarGroupDragRailTests.Remote(document: data))
            services.sidebarDoc.store = document
            document.refresh()
            _ = await RapidWorkspaceCreateTests.wait(within: .seconds(60)) { document.isActive }
            let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"pass-sections","workspace_key":"pass-sections-home"}"#.utf8))
            let state = WindowState(record: record)
            services.windows.registry.provisional[state.id] = plan.keys
            self.plan = plan
            self.services = services
            self.document = document
            self.state = state
            feed = SidebarRowFeed(schedule: { [frames] work in frames.work.append(work) })
            faces.keepsSections = keeps
            services.sidebarDoc.identities = keeps ? SidebarRowIdentities.workspaces(schedule: { [turns] work in turns.work.append(work) }) : nil
            show()
        }

        /// The document's projection over the live workspaces, as the app's follow makes it after a change.
        func show() { document.show(live: services.sidebarDoc.docMachines.liveRefs()) }

        /// The window's rows pass under observation tracking, as the app's stream runs it; `named` gets its rows.
        func pass() -> [CmuxNextSidebar.SidebarSection] {
            named.keys.removeAll(keepingCapacity: true)
            let source = feed.rowSource, names = self.named
            let counting: SidebarMapping.RowSource = { workspace, machine, make in
                names.keys.append(workspace.id)
                return source(workspace, machine, make)
            }
            return withObservationTracking {
                SidebarBridge.passSections(services, window: state, feed: feed, faces: faces, rows: counting).0
            } onChange: {}
        }

        /// One display frame (the feed's flush), then the identity table's turns until it has no workspace left to
        /// observe (it takes 512 a turn).
        func frame() {
            let work = frames.work
            frames.work.removeAll()
            work.forEach { $0() }
            while !turns.work.isEmpty {
                let work = turns.work
                turns.work.removeAll()
                work.forEach { $0() }
            }
        }

        /// The pass with no tracking, its fill and a frame: the steady state, with nothing left to show.
        func settle() {
            _ = feed.fill(SidebarBridge.passSections(services, window: state, feed: feed, faces: faces, rows: feed.rowSource).0)
            frame()
        }

        /// The pass under a tracking of its own: the answer is set by the first write of a value this pass read.
        func tracked() -> Woke {
            let woke = Woke()
            _ = withObservationTracking {
                SidebarBridge.passSections(services, window: state, feed: feed, faces: faces, rows: feed.rowSource).0
            } onChange: { woke.value = true }
            return woke
        }

        /// What a pass that keeps nothing lists now: a new feed, face buffers that keep no section, and every
        /// workspace's key and resource id read from its model.
        func reference() -> [CmuxNextSidebar.SidebarSection] {
            let table = services.sidebarDoc.identities
            services.sidebarDoc.identities = nil
            defer { services.sidebarDoc.identities = table }
            let fresh = SidebarRowFeed(schedule: { _ in })
            defer { fresh.reset() }
            let plain = SidebarFaceBatch()
            plain.keepsSections = false
            return fresh.fill(SidebarBridge.passSections(services, window: state, feed: fresh, faces: plain, rows: fresh.rowSource).0)
        }

        /// The members the document's group `group` lists, in its order.
        func placed(_ group: Int) -> [String] {
            for case let .group(found) in document.shown?.machines[SidebarPassSectionsByChangeTests.session] ?? [] where found.id == "g_\(group)" {
                return found.members.map(\.workspaceID)
            }
            return []
        }
    }

    /// The rows `sections` list: loose rows, groups, and the groups' members.
    static func shape(_ sections: [CmuxNextSidebar.SidebarSection]) -> (top: Int, groups: Int, members: Int) {
        var shape = (top: 0, groups: 0, members: 0)
        for node in sections.flatMap(\.nodes) {
            switch node {
            case .workspace: shape.top += 1
            case let .group(group):
                shape.groups += 1
                shape.members += group.workspaces.count
            case .item: break
            }
        }
        return shape
    }

    /// One pass after `change`, which changes one row of the document: the sections it built again and the rows it named.
    private func measure(_ fixture: Fixture, _ name: String, _ change: () throws -> Void) rethrows -> (rebuilt: Int, named: Int) {
        try change()
        fixture.show()
        _ = SidebarPerfCounters.report(reset: true)
        let start = DispatchTime.now().uptimeNanoseconds
        let sections = fixture.pass()
        let wall = DispatchTime.now().uptimeNanoseconds &- start
        _ = fixture.feed.fill(sections)
        fixture.frame()
        let counted = SidebarPerfCounters.report(reset: true)
        let named = fixture.named.keys
        let rebuilt = Set(named.map(fixture.plan.sectionNumber(of:))).count
        print("PASS-SECTIONS rows=\(fixture.plan.keys.count) change=\(name) sections=\(fixture.plan.sections) rebuilt=\(rebuilt)"
            + " rows_named=\(named.count) row_maps=\(counted["row_maps"] ?? 0) row_maps_unchanged=\(counted["row_maps_unchanged"] ?? 0)"
            + " row_flushes=\(counted["row_flushes"] ?? 0) pass_us=\(String(format: "%.1f", Double(wall) / 1000)) build=\(Self.build)")
        return (rebuilt, named.count)
    }

    @Test(arguments: sizes)
    func oneRowsChangeInTheDocumentBuildsOneSectionAgain(n: Int) async throws {
        let fixture = try await Fixture(n)
        defer { fixture.feed.reset() }
        let plan = fixture.plan
        try #require(fixture.services.sidebarDoc.isActive && fixture.services.sidebarDoc.store === fixture.document,
                     "fixture: the window's rows are not on the sidebar document")
        // The window's first pass names every row; the second is the steady state.
        var listed: [CmuxNextSidebar.SidebarSection] = []
        for _ in 0 ..< 2 {
            listed = fixture.feed.fill(fixture.pass())
            fixture.frame()
        }
        let shape = Self.shape(listed)
        try #require(shape.top == plan.top && shape.groups == plan.groups && shape.top + shape.members == n,
                     "fixture: the pass lists \(shape) of \(n) workspaces (\(plan.top) loose, \(plan.groups) groups)")

        // A pass with nothing changed: it names no row.
        let unchanged = measure(fixture, "none") {}

        // A member moves to the top of its group: what a finished turn does to its chat's row.
        let middle = plan.groups / 2
        let members = plan.members(of: middle)
        let first = try #require(members.first)
        let mover = try #require(members.last)
        try #require(members.count > 2 && fixture.placed(middle) == members, "fixture: group \(middle) places \(fixture.placed(middle).count) members")
        var shown = fixture.document.shownChanges
        let moved = measure(fixture, "member_to_top") {
            fixture.document.move(["w_\(mover)"], to: SidebarDocTarget(section: Self.section, parent: "g_\(middle)", before: "w_\(first)"), title: "move")
        }
        #expect(fixture.document.shownChanges != shown && fixture.placed(middle).first == mover,
                "the path under test did not run: group \(middle) starts with \(fixture.placed(middle).first ?? "none")")

        // A member is archived: the document moves it to the end of its group and marks it.
        let other = middle + 1
        let marked = try #require(plan.members(of: other).first)
        shown = fixture.document.shownChanges
        let archived = try measure(fixture, "member_archived") {
            try fixture.document.setArchived(["w_\(marked)"], archived: true, title: "archive")
        }
        #expect(fixture.document.shownChanges != shown, "the path under test did not run: the archive changed nothing the document shows")

        #expect(unchanged.rebuilt == 0 && unchanged.named == 0,
                "rows \(n): a pass with no change built \(unchanged.rebuilt) of \(plan.sections) sections again and named \(unchanged.named) rows")
        #expect(moved.rebuilt <= 1 && moved.named <= members.count,
                "rows \(n): one member's move to the top of its group built \(moved.rebuilt) of \(plan.sections) sections again and named \(moved.named) rows (the group has \(members.count))")
        #expect(archived.rebuilt <= 1 && archived.named <= plan.members(of: other).count,
                "rows \(n): one member archived built \(archived.rebuilt) of \(plan.sections) sections again and named \(archived.named) rows (the group has \(plan.members(of: other).count))")
    }

    /// Counted with no counter in the app: the pass runs under a tracking of the test's own, one value of one
    /// workspace's model is written, and that tracking woke or it did not. A tracking that did not wake is still
    /// armed and takes the next workspace; one that woke is spent, so the list is settled and the pass tracked again
    /// (two passes for each value the pass read). Every workspace at 200, one in 25 at 1,500:
    ///
    ///     PASS-OBSERVED rows=N pass=none probed_rows=<> read_key=<> read_resource_id=<> ... row_values_read=<sum>
    ///         registrations_scaled=<the sum scaled to N rows> build=<>
    ///
    /// Only the workspaces' own values are probed (`probes`): the stores, the document and the settings a pass reads
    /// once are not in the count. A probe writes a value and puts it back, which leaves the list as it was; the end of
    /// the test changes one key and one resource id for good, and each must wake the pass (`PASS-WOKEN`).
    ///
    /// `pinned` is counted by itself. A window whose layout nothing owns (this fixture's: no daemon answers for the
    /// layout) lists pinned workspaces in the legacy Pinned section, and that projection asks every workspace's
    /// `pinned` on every pass (`SidebarTopProjection.apply`): there the count is one read for each workspace, no more.
    /// A window whose layout is owned reads the layout's top items instead, and the count is 0. The line names which
    /// (`projection=`). The four other values are 0 under both.
    @Test(arguments: sizes)
    func aPassWithNoChangeReadsNoRowUnderObservation(n: Int) async throws {
        let fixture = try await Fixture(n)
        defer { fixture.feed.reset() }
        try #require(fixture.services.sidebarDoc.isActive && fixture.services.sidebarDoc.store === fixture.document,
                     "fixture: the window's rows are not on the sidebar document")
        for _ in 0 ..< 2 { fixture.settle() }
        let models = fixture.services.machines.local.store.workspaces
        try #require(models.count == n, "fixture: the store holds \(models.count) of \(n) workspaces")
        let probed = stride(from: 0, to: n, by: n <= 200 ? 1 : n / 60).map { models[$0] }

        var read: [(name: String, rows: Int)] = []
        for probe in Self.probes {
            var rows = 0
            var armed: Woke?
            for model in probed {
                if armed == nil {
                    fixture.settle()
                    armed = fixture.tracked()
                }
                probe.write(model)
                if armed?.value == true {
                    rows += 1
                    armed = nil
                }
            }
            read.append((probe.name, rows))
        }
        fixture.settle()

        let values = read.reduce(0) { $0 + $1.rows }
        // The projection this window's pass takes, asked as the pass asks it (`SidebarBridge.passSections`).
        let legacy = SidebarTopProjection.make(fixture.services.sidebarLayout, machines: fixture.services.machines,
                                               room: fixture.state.profileID.rawValue) == .legacy
        let projection = legacy ? "legacy" : "layout"
        let pinned = read.first(where: { $0.name == "pinned" })?.rows ?? 0
        let others = values - pinned
        let pinnedExpected = legacy ? probed.count : 0
        print("PASS-OBSERVED rows=\(n) pass=none probed_rows=\(probed.count) " + read.map { "read_\($0.name)=\($0.rows)" }.joined(separator: " ")
            + " row_values_read=\(values) registrations_scaled=\(values * n / max(1, probed.count)) projection=\(projection) build=\(Self.build)")
        // One literal: an expectation's comment is a `Comment`, and a `String` put together with `+` is not one.
        let byName = read.map { "\($0.name) \($0.rows)" }.joined(separator: ", ")
        #expect(others == 0, "rows \(n): a pass with no change read \(others) values of \(probed.count) workspaces under observation besides pinned: \(byName)")
        #expect(pinned == pinnedExpected,
                "rows \(n): a pass with no change read pinned of \(pinned) of \(probed.count) workspaces under the \(projection) projection, which reads \(pinnedExpected): \(byName)")

        // The pass reads no workspace's key or resource id itself, and a real change of one must still reach it: the
        // table hears the change in its own turn and moves the counter the pass read.
        let model = models[n / 2]
        fixture.settle()
        let key = model.key
        let keyed = fixture.tracked()
        model.key = WorkspaceKey(rawValue: "pass-sections-moved")
        fixture.frame()
        model.key = key
        fixture.settle()
        let resource = model.resourceID
        let placed = fixture.tracked()
        model.resourceID = ResourceID(rawValue: "pass-sections-moved")
        fixture.frame()
        model.resourceID = resource
        fixture.settle()
        print("PASS-WOKEN rows=\(n) key=\(keyed.value) resource_id=\(placed.value) build=\(Self.build)")
        #expect(keyed.value, "rows \(n): a workspace's key changed and the pass, which reads it from the table, was not woken")
        #expect(placed.value, "rows \(n): a workspace's resource id changed and the pass, which reads it from the table, was not woken")
    }

    /// One line a node, for a failure's text: where two lists first differ.
    static func lines(_ sections: [CmuxNextSidebar.SidebarSection]) -> [String] {
        sections.flatMap(\.nodes).flatMap { node -> [String] in
            switch node {
            case let .workspace(row): return ["row \(row.id.rawValue) \(row.title)"]
            case let .group(group): return ["group \(group.id.rawValue)"] + group.workspaces.map { "member \($0.id.rawValue) \($0.title)" }
            case .item: return ["item"]
            }
        }
    }

    static func difference(_ kept: [CmuxNextSidebar.SidebarSection], _ plain: [CmuxNextSidebar.SidebarSection]) -> String {
        let a = lines(kept), b = lines(plain)
        guard a != b else { return "the same rows in the same order; a row's content differs beyond its title" }
        let at = Array(zip(a, b)).firstIndex { $0.0 != $0.1 } ?? min(a.count, b.count)
        return "line \(at) of \(a.count) and \(b.count): kept \(a.indices.contains(at) ? a[at] : "nothing"), plain \(b.indices.contains(at) ? b[at] : "nothing")"
    }

    /// After each of a list of changes, the keeping pass lists what a pass that keeps nothing lists. Each step is the
    /// change, the pass that follows it with its fill and frame (the rows' patches land), then one more pass, which
    /// must name no row, compared with the plain one:
    ///
    ///     PASS-EQUIVALENT rows=N step=<name> doc_changed=<> rows_named=<by the change's pass> named_again=<> same=<>
    @Test func aKeepingPassListsWhatAPlainPassLists() async throws {
        let n = 200
        let fixture = try await Fixture(n)
        defer { fixture.feed.reset() }
        let plan = fixture.plan
        try #require(fixture.services.sidebarDoc.isActive && fixture.services.sidebarDoc.store === fixture.document,
                     "fixture: the window's rows are not on the sidebar document")
        for _ in 0 ..< 2 { fixture.settle() }
        let models = fixture.services.machines.local.store.workspaces
        try #require(models.count == n, "fixture: the store holds \(models.count) of \(n) workspaces")

        var kept: [CmuxNextSidebar.SidebarSection] = []
        func step(_ name: String, _ change: () throws -> Void) rethrows {
            let shown = fixture.document.shownChanges
            try change()
            fixture.show()
            _ = fixture.feed.fill(fixture.pass())
            let named = fixture.named.keys.count
            fixture.frame()
            kept = fixture.feed.fill(fixture.pass())
            let again = fixture.named.keys.count
            fixture.frame()
            let plain = fixture.reference()
            print("PASS-EQUIVALENT rows=\(n) step=\(name) doc_changed=\(fixture.document.shownChanges != shown) rows_named=\(named)"
                + " named_again=\(again) same=\(kept == plain) build=\(Self.build)")
            #expect(kept == plain, "\(name): the keeping pass and a plain pass list different rows: \(Self.difference(kept, plain))")
            #expect(again == 0, "\(name): the pass after the change's own pass named \(again) rows")
        }

        step("none") {}
        let fourth = plan.members(of: 4), fifth = plan.members(of: 5), sixth = plan.members(of: 6)
        try #require(fourth.count > 2 && fifth.count > 2 && sixth.count > 2, "fixture: the groups hold \(fourth.count), \(fifth.count) and \(sixth.count) members")
        step("member_to_top") {
            fixture.document.move(["w_\(fourth[fourth.count - 1])"], to: SidebarDocTarget(section: Self.section, parent: "g_4", before: "w_\(fourth[0])"), title: "move")
        }
        // A row's content changes with no change of the list: the feed maps the row again in its frame, and the kept
        // section must hold the new row.
        let renamed = try #require(models.first { $0.id == plan.members(of: 2)[1] })
        step("renamed") { renamed.name = "pass-sections-renamed" }
        let titles = Self.lines(kept).filter { $0.hasSuffix(" pass-sections-renamed") }
        #expect(titles.count == 1, "the path under test did not run: \(titles.count) rows read the new name")
        try step("member_archived") { try fixture.document.setArchived(["w_\(fifth[0])"], archived: true, title: "archive") }
        step("member_to_other_group") {
            fixture.document.move(["w_\(plan.members(of: 1)[0])"], to: SidebarDocTarget(section: Self.section, parent: "g_6", before: "w_\(sixth[0])"), title: "move")
        }
        step("member_to_loose") {
            fixture.document.move(["w_\(plan.members(of: 2)[0])"], to: SidebarDocTarget(section: Self.section, before: "w_\(plan.keys[0])"), title: "move")
        }
        // The pass's by-value inputs change (the workspaces a first run shows): every section is named again.
        step("first_run_subset") { fixture.state.onboardingVisibleWorkspaceIDs = Set(plan.keys.enumerated().filter { $0.offset % 2 == 0 }.map(\.element)) }
        step("first_run_over") { fixture.state.onboardingVisibleWorkspaceIDs = nil }
        // A workspace's key changes for good and comes back: the pass reads it from the table in one step, from the model in the next.
        let moving = models[n / 3], key = moving.key
        step("key_changed") { moving.key = WorkspaceKey(rawValue: "pass-sections-moved") }
        step("key_back") { moving.key = key }
    }

    /// With the switch off the pass is the one it was: it names every row, whatever changed.
    @Test func withTheSwitchOffAPassNamesEveryRow() async throws {
        let n = 200
        let fixture = try await Fixture(n, keeps: false)
        defer { fixture.feed.reset() }
        try #require(fixture.services.sidebarDoc.isActive && fixture.services.sidebarDoc.store === fixture.document,
                     "fixture: the window's rows are not on the sidebar document")
        for _ in 0 ..< 2 { fixture.settle() }
        _ = fixture.feed.fill(fixture.pass())
        fixture.frame()
        #expect(fixture.named.keys.count == n, "the switch is off and a pass with no change named \(fixture.named.keys.count) of \(n) rows")
    }
}
