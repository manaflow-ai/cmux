import CmuxNextCompat
import CmuxNextSidebar
import Observation
import Testing

/// A sidebar row used to learn that it changed by observing everything its mapping read, so a value every row reads
/// woke every row on one write, and arming the observations again was most of the main thread in a window of a
/// thousand workspaces. A keyed feed (`SidebarRowFeed.hears`) maps a row when a writer names its workspace
/// (`WorkspaceRowChanges`), and every row when one says all changed.
///
/// The rows here read one `@Observable` value every row shares and one cell of their own. Not audited
/// (`audits: false`, a release build) no row observes anything: only a name maps a row, at 200 rows as at 2,000.
/// Audited (`audits: true`, debug builds and tests) the rows observe their reads too, and a row an observation woke
/// that no writer named and whose map changed is a miss (`keyMisses`, `onMiss`), counted one frame after the map that
/// showed it. Every count is of work (maps, patches, scheduled frames); a frame runs only when the test runs it. A
/// test whose writes are all named runs both ways and ends on `expectNoMisses`.
@MainActor @Suite struct SidebarRowFeedKeyedTests {
    static let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)

    /// What the rows read: one value every row reads, and one cell a workspace.
    final class Source {
        @Observable final class Shared {
            var value = 0
        }

        @Observable final class Cell {
            var title: String
            /// Read by the row's mapping and not shown: a write wakes an audited row and leaves its row equal.
            var noise = 0
            init(_ title: String) { self.title = title }
        }

        let shared = Shared()
        private var cells: [WorkspaceID: Cell] = [:]

        func cell(_ id: WorkspaceID) -> Cell {
            if let cell = cells[id] { return cell }
            let cell = Cell("title \(id.rawValue)")
            cells[id] = cell
            return cell
        }
    }

    /// One window's keyed feed over spaces of rows, hearing its own `WorkspaceRowChanges`; its frames run only in
    /// `frame()`.
    @MainActor final class Fixture {
        final class Frames { var work: [@MainActor @Sendable () -> Void] = [] }
        let frames = Frames()
        let source = Source()
        let changes = WorkspaceRowChanges()
        /// The workspaces the window holds (`keeps`).
        var held: Set<WorkspaceID> = []
        private(set) var feed: SidebarRowFeed!
        /// Row maps, per workspace.
        private(set) var maps: [WorkspaceID: Int] = [:]
        /// The rows the feed sent as patches.
        private(set) var patches: [SidebarWorkspace] = []
        /// The rows `onMiss` was told, in order.
        private(set) var missed: [WorkspaceID] = []

        init(audits: Bool) {
            let frames = frames
            feed = SidebarRowFeed(schedule: { frames.work.append($0) }, keeps: { [unowned self] in self.held.contains($0) })
            feed.onChange = { [unowned self] in self.patches += $0 }
            feed.hears(changes, audits: audits, onMiss: { [unowned self] in self.missed.append($0) })
        }

        static func space(_ name: String, _ count: Int = 200) -> [WorkspaceID] { (0..<count).map { WorkspaceID("\(name)\($0)") } }

        /// The title row `id` shows when it is current.
        func title(_ id: WorkspaceID) -> String { "\(source.cell(id).title) shared \(source.shared.value)" }

        /// The structural pass and its fill for a window that shows `space`: its rows, filled.
        @discardableResult func show(_ space: [WorkspaceID]) -> [SidebarWorkspace] {
            held.formUnion(space)
            feed.beginPass(inputs: 0)
            let source = source
            let rows = space.map { id in
                feed.row(id, machine: .local) { [unowned self] in
                    self.maps[id, default: 0] += 1
                    let cell = source.cell(id)
                    _ = cell.noise
                    return SidebarWorkspace(id: id, machineID: .local, title: "\(cell.title) shared \(source.shared.value)")
                }
            }
            return feed.fill([SidebarSection(kind: .machine(SidebarRowFeedKeyedTests.machine), nodes: rows.map { .workspace($0) })]).flatMap(\.workspaces)
        }

        /// ONE display frame: the work the feed scheduled before it runs, and nothing that work schedules. Returns
        /// how many pieces of work ran.
        @discardableResult func frame() -> Int {
            let work = frames.work
            frames.work.removeAll()
            for item in work { item() }
            return work.count
        }

        /// Frames until the feed has nothing scheduled (its flush, its checks of parked rows).
        func settle() { while frame() > 0 {} }

        /// Work scheduled for the next frame.
        var pending: Int { frames.work.count }
        var mapCount: Int { maps.values.reduce(0, +) }

        /// The rows mapped by `body` and the ONE frame after it, per workspace.
        @discardableResult func mapped(_ body: () -> Void) -> [WorkspaceID: Int] {
            let before = maps
            body()
            frame()
            var delta: [WorkspaceID: Int] = [:]
            for (id, count) in maps where count != before[id] ?? 0 { delta[id] = count - (before[id] ?? 0) }
            return delta
        }

        /// Every write so far was named: once the frames settle, the audit counted no miss.
        func expectNoMisses(sourceLocation: SourceLocation = #_sourceLocation) {
            settle()
            #expect(feed.keyMisses.isEmpty && missed.isEmpty && changes.misses == 0,
                    "named writes were counted as misses: \(feed.keyMisses.map { "\($0.key.rawValue)=\($0.value)" }.sorted())", sourceLocation: sourceLocation)
        }
    }

    // MARK: Not audited: only a name maps a row

    @Test func aWriteToTheValueEveryRowReadsMapsNoRow() {
        let fixture = Fixture(audits: false), a = Fixture.space("a")
        fixture.show(a)
        fixture.settle()
        #expect(fixture.mapCount == a.count, "the pass maps each new row once")
        let mapped = fixture.mapped { fixture.source.shared.value = 1 }
        #expect(mapped.isEmpty, "a write nobody named mapped \(mapped.count) of \(a.count) rows")
        #expect(fixture.pending == 0 && fixture.patches.isEmpty, "a write nobody named scheduled a frame or sent a patch")
        #expect(fixture.feed.keyMisses.isEmpty, "a feed that does not audit counted a miss")
    }

    @Test(arguments: [200, 2000], [false, true]) func aNamedRowMapsAloneAtAnySize(count: Int, audits: Bool) {
        let fixture = Fixture(audits: audits), a = Fixture.space("a", count), changed = a[count / 2]
        fixture.show(a)
        fixture.settle()
        let mapped = fixture.mapped {
            fixture.source.cell(changed).title = "new"
            fixture.changes.changed(changed.rawValue)
        }
        #expect(mapped == [changed: 1], "one named row mapped \(mapped.values.reduce(0, +)) rows in \(mapped.count) workspaces of \(count)")
        #expect(fixture.patches.map(\.title) == ["new shared 0"])
        #expect(fixture.pending == 0, "the frame that mapped the named row scheduled another")
        #expect(fixture.changes.named == 1)
        fixture.expectNoMisses()
    }

    @Test(arguments: [false, true]) func fiveNamedRowsMapFive(audits: Bool) {
        let fixture = Fixture(audits: audits), a = Fixture.space("a"), changed = [a[0], a[17], a[42], a[101], a[199]]
        fixture.show(a)
        fixture.settle()
        // One report of three workspaces and two reports of one each: a frame maps what they name together.
        let mapped = fixture.mapped {
            for id in changed { fixture.source.cell(id).title = "new \(id.rawValue)" }
            fixture.changes.changed(changed.prefix(3).map(\.rawValue))
            for id in changed.dropFirst(3) { fixture.changes.changed(id.rawValue) }
        }
        #expect(mapped == Dictionary(uniqueKeysWithValues: changed.map { ($0, 1) }), "five named rows mapped \(mapped.values.reduce(0, +)) rows")
        #expect(Set(fixture.patches.map(\.id)) == Set(changed) && fixture.patches.count == 5)
        #expect(fixture.changes.named == 5)
        fixture.expectNoMisses()
    }

    @Test(arguments: [false, true]) func aRowNamedFiveTimesBeforeTheFrameMapsOnce(audits: Bool) {
        let fixture = Fixture(audits: audits), a = Fixture.space("a"), changed = a[9]
        fixture.show(a)
        fixture.settle()
        let mapped = fixture.mapped {
            for tick in 0..<5 {
                fixture.source.cell(changed).title = "tick \(tick)"
                fixture.changes.changed(changed.rawValue)
            }
        }
        #expect(mapped == [changed: 1], "a row named five times in one frame mapped \(mapped.values.reduce(0, +)) times")
        #expect(fixture.patches.map(\.title) == ["tick 4 shared 0"], "the frame sends the row as it is at the frame, once")
        // The same name in two list reports and twice in one of them, as two writers of one workspace give it.
        let again = fixture.mapped {
            fixture.source.cell(changed).title = "listed"
            fixture.changes.changed([changed.rawValue, changed.rawValue])
            fixture.changes.changed([changed.rawValue])
        }
        #expect(again == [changed: 1], "a row named three times in two reports mapped \(again.values.reduce(0, +)) times")
        fixture.expectNoMisses()
    }

    @Test(arguments: [200, 2000], [false, true]) func changedAllMapsEveryRowOnceInOneFrame(count: Int, audits: Bool) {
        let fixture = Fixture(audits: audits), a = Fixture.space("a", count)
        fixture.show(a)
        fixture.settle()
        fixture.source.shared.value = 7
        fixture.changes.changedAll("x")
        #expect(fixture.pending == 1, "changedAll scheduled \(fixture.pending) pieces of work, not one flush")
        let before = fixture.maps
        #expect(fixture.frame() == 1)
        // One frame, every row: nothing is left for a second frame (no slicing).
        #expect(fixture.pending == 0, "changedAll left \(fixture.pending) pieces of work for a later frame")
        let twice = a.filter { fixture.maps[$0] != (before[$0] ?? 0) + 1 }
        #expect(twice.isEmpty, "\(twice.count) of \(count) rows were not mapped exactly once by changedAll")
        #expect(fixture.patches.count == count && fixture.patches.allSatisfy { $0.title.hasSuffix("shared 7") })
        #expect(fixture.changes.alls["x"] == 1)
        #expect(fixture.changes.alls.count == 1 && fixture.changes.named == 0, "changedAll is counted by its cause, not as names")
        fixture.expectNoMisses()
    }

    /// One settings write moves two of the values every row reads (the settings snapshot, and the design settings
    /// it is applied to), and each says `changedAll`: two reports before one frame map each row once in that frame,
    /// and a second pair maps each once again in the next.
    @Test(arguments: [false, true]) func twoChangedAllBeforeOneFrameMapEachRowOnce(audits: Bool) {
        let count = 2000, fixture = Fixture(audits: audits), a = Fixture.space("a", count)
        fixture.show(a)
        fixture.settle()
        for round in 1...2 {
            let before = fixture.mapCount
            fixture.source.shared.value = round
            fixture.changes.changedAll("SettingsController.snapshot")
            fixture.changes.changedAll("DesignSettings")
            #expect(fixture.pending == 1, "round \(round): two changedAll scheduled \(fixture.pending) pieces of work, not one flush")
            #expect(fixture.frame() == 1)
            #expect(fixture.mapCount - before == count, "round \(round): two changedAll in one frame ran \(fixture.mapCount - before) maps for \(count) rows")
            let off = a.filter { fixture.maps[$0] != 1 + round }
            #expect(off.isEmpty, "round \(round): \(off.count) of \(count) rows were not mapped exactly once")
            #expect(fixture.pending == 0, "round \(round): \(fixture.pending) pieces of work were left for a later frame")
        }
        #expect(fixture.changes.alls == ["SettingsController.snapshot": 2, "DesignSettings": 2])
        #expect(fixture.patches.count == 2 * count, "each row is sent once a frame: \(fixture.patches.count) patches")
        fixture.expectNoMisses()
    }

    @Test(arguments: [false, true]) func anIdNoRowHasMapsNothing(audits: Bool) {
        let fixture = Fixture(audits: audits), a = Fixture.space("a")
        fixture.show(a)
        fixture.settle()
        let mapped = fixture.mapped {
            fixture.changes.changed("nobody")
            fixture.changes.changed(["nobody", "nobody-else"])
            fixture.changes.changed([String]())
        }
        #expect(mapped.isEmpty, "a name no row has mapped \(mapped.count) rows")
        #expect(fixture.pending == 0 && fixture.patches.isEmpty, "a name no row has scheduled a frame or sent a patch")
        fixture.expectNoMisses()
    }

    /// A reporter that knows only a tab, a surface or a session names the workspaces the app's lookup gives; with no
    /// lookup set, or none that holds the key, it names nothing.
    @Test func aReportByTabSurfaceOrSessionNamesTheWorkspacesThatHoldIt() {
        let fixture = Fixture(audits: false), a = Fixture.space("a")
        fixture.show(a)
        fixture.settle()
        let unset = fixture.mapped {
            fixture.changes.changed(tab: "t")
            fixture.changes.changed(surface: 7)
            fixture.changes.changed(session: "s")
        }
        #expect(unset.isEmpty && fixture.changes.named == 0, "a report with no lookup set named a row")
        fixture.changes.resolvers.tab = { $0 == "t" ? [a[1].rawValue] : [] }
        fixture.changes.resolvers.surface = { $0 == 7 ? [a[2].rawValue] : [] }
        fixture.changes.resolvers.session = { $0 == "s" ? [a[3].rawValue, a[4].rawValue] : [] }
        for id in a.prefix(6) { fixture.source.cell(id).title = "new \(id.rawValue)" }
        let tab = fixture.mapped { fixture.changes.changed(tab: "t") }
        let surface = fixture.mapped { fixture.changes.changed(surface: 7) }
        let session = fixture.mapped { fixture.changes.changed(session: "s") }
        let other = fixture.mapped {
            fixture.changes.changed(tab: "other")
            fixture.changes.changed(surface: 8)
            fixture.changes.changed(session: "other")
        }
        #expect(tab == [a[1]: 1] && surface == [a[2]: 1] && session == [a[3]: 1, a[4]: 1])
        #expect(other.isEmpty, "a key no workspace holds mapped \(other.count) rows")
    }

    @Test(arguments: [false, true]) func aParkedRowNamedWhileHiddenMapsNothingAndMapsOnceWhenItsSpaceShows(audits: Bool) {
        let fixture = Fixture(audits: audits), a = Fixture.space("a"), b = Fixture.space("b"), changed = a[5]
        fixture.show(a)
        fixture.show(b)
        fixture.settle()
        let maps = fixture.mapCount
        #expect(maps == 400)
        for tick in 0..<20 { // an agent's status ticks in the hidden space, each tick named
            fixture.source.cell(changed).title = "tick \(tick)"
            fixture.changes.changed(changed.rawValue)
        }
        fixture.settle()
        #expect(fixture.mapCount == maps, "a named row nobody sees was mapped \(fixture.mapCount - maps) times")
        #expect(fixture.patches.isEmpty, "a named row nobody sees sent \(fixture.patches.count) patches")
        let rows = fixture.show(a)
        #expect(rows.first { $0.id == changed }?.title == "tick 19 shared 0", "the row shows an old title when its space shows again")
        #expect(fixture.mapCount == maps + 1, "showing the space mapped \(fixture.mapCount - maps) rows for one named row")
        fixture.settle()
        #expect(fixture.mapCount == maps + 1 && fixture.patches.isEmpty, "the row its space's pass mapped was mapped or sent again by a frame")
        // Listed again, the row maps by name as any listed row does.
        let mapped = fixture.mapped {
            fixture.source.cell(changed).title = "shown"
            fixture.changes.changed(changed.rawValue)
        }
        #expect(mapped == [changed: 1] && fixture.patches.map(\.title) == ["shown shared 0"])
        fixture.expectNoMisses()
    }

    /// changedAll while a space is hidden: the shown space's rows map in the frame, the hidden space's rows map when
    /// their space shows (each once), and send no patch before.
    @Test(arguments: [false, true]) func changedAllReachesParkedRowsWhenTheirSpaceShows(audits: Bool) {
        let fixture = Fixture(audits: audits), a = Fixture.space("a", 50), b = Fixture.space("b", 50)
        fixture.show(a)
        fixture.show(b)
        fixture.settle()
        let before = fixture.maps
        fixture.source.shared.value = 3
        fixture.changes.changedAll("x")
        fixture.settle()
        #expect(b.allSatisfy { fixture.maps[$0] == (before[$0] ?? 0) + 1 }, "a shown row was not mapped once")
        #expect(a.allSatisfy { fixture.maps[$0] == before[$0] }, "a hidden row was mapped by a frame")
        #expect(Set(fixture.patches.map(\.id)) == Set(b) && fixture.patches.count == b.count)
        let rows = fixture.show(a)
        #expect(rows.allSatisfy { $0.title.hasSuffix("shared 3") }, "a hidden space shows rows from before changedAll")
        #expect(a.allSatisfy { fixture.maps[$0] == (before[$0] ?? 0) + 1 }, "a hidden row was not mapped once when its space showed")
        fixture.expectNoMisses()
    }

    /// THE STALE CASE the audit exists for. A feed that does not audit has no observation: a write no writer names
    /// leaves the row as it was, in the frame and in every later pass, until some writer names it. Pinned here so a
    /// change that hides it (a feed that observes after all, a pass that maps every row) is a decision, not a drift.
    @Test func aRowWrittenButNotNamedStaysAsItWas() {
        let fixture = Fixture(audits: false), a = Fixture.space("a"), written = a[11]
        fixture.show(a)
        fixture.settle()
        let maps = fixture.mapCount
        fixture.source.cell(written).title = "written"
        fixture.settle()
        #expect(fixture.mapCount == maps && fixture.patches.isEmpty && fixture.pending == 0, "a row no writer named was mapped")
        // A structural pass (a reorder) names the row and gets it as last mapped.
        let rows = fixture.show(a)
        fixture.settle()
        #expect(rows.first { $0.id == written }?.title == "title \(written.rawValue) shared 0", "an unnamed write reached the row through a pass")
        #expect(fixture.mapCount == maps, "a pass mapped \(fixture.mapCount - maps) known rows")
        #expect(fixture.feed.keyMisses.isEmpty && fixture.missed.isEmpty, "a feed that does not audit counted a miss")
        // Another row's name does not carry it either; its own name does.
        #expect(fixture.mapped { fixture.changes.changed(a[12].rawValue) } == [a[12]: 1])
        #expect(fixture.patches.isEmpty, "naming a row that did not change sent a patch")
        #expect(fixture.mapped { fixture.changes.changed(written.rawValue) } == [written: 1])
        #expect(fixture.patches.map(\.title) == ["written shared 0"])
    }

    // MARK: Audited: a row an observation woke that no writer named is a miss

    @Test func anUnnamedWriteToARowIsAMissForThatRowAndTheRowStillShowsIt() {
        let fixture = Fixture(audits: true), a = Fixture.space("a"), written = a[11]
        fixture.show(a)
        fixture.settle()
        let mapped = fixture.mapped { fixture.source.cell(written).title = "written" }
        #expect(mapped == [written: 1], "one row's write mapped \(mapped.values.reduce(0, +)) rows")
        #expect(fixture.feed.keyMisses.isEmpty && fixture.pending == 1, "the miss waits one frame for a late name")
        fixture.frame()
        #expect(fixture.feed.keyMisses == [written: 1], "misses: \(fixture.feed.keyMisses.map { "\($0.key.rawValue)=\($0.value)" }.sorted())")
        #expect(fixture.missed == [written], "onMiss fired \(fixture.missed.count) times")
        // The audit only counts: the row is current, as before rows were keyed.
        #expect(fixture.patches.map(\.title) == ["written shared 0"])
        #expect(fixture.show(a).first { $0.id == written }?.title == "written shared 0")
        // A second unnamed write is a second miss of the same row.
        fixture.settle()
        fixture.mapped { fixture.source.cell(written).title = "again" }
        fixture.settle()
        #expect(fixture.feed.keyMisses == [written: 2] && fixture.missed == [written, written])
        #expect(fixture.changes.misses == 2, "the changes count the misses of every feed")
    }

    /// The name before the write or after it, in the same frame: the writer named the row, so no miss.
    @Test(arguments: [false, true]) func aWriteNamedInTheSameFrameIsNoMiss(namedFirst: Bool) {
        let fixture = Fixture(audits: true), a = Fixture.space("a"), written = a[11]
        fixture.show(a)
        fixture.settle()
        let mapped = fixture.mapped {
            if namedFirst { fixture.changes.changed(written.rawValue) }
            fixture.source.cell(written).title = "written"
            if !namedFirst { fixture.changes.changed(written.rawValue) }
        }
        #expect(mapped == [written: 1], "a write and its name mapped \(mapped.values.reduce(0, +)) rows")
        #expect(fixture.patches.map(\.title) == ["written shared 0"])
        fixture.expectNoMisses()
        // The name was this frame's: an unnamed write in a later frame is a miss again.
        fixture.mapped { fixture.source.cell(written).title = "later" }
        fixture.settle()
        #expect(fixture.feed.keyMisses == [written: 1], "a name of an earlier frame covered a later write")
    }

    @Test func anObservationWakeThatChangesNothingInTheRowIsNoMiss() {
        let fixture = Fixture(audits: true), a = Fixture.space("a"), woken = a[11]
        fixture.show(a)
        fixture.settle()
        // A value the mapping reads and the row does not show.
        let noise = fixture.mapped { fixture.source.cell(woken).noise += 1 }
        #expect(noise.count <= 1 && noise.keys.allSatisfy { $0 == woken }, "one row's wake mapped other rows: \(noise.count)")
        // The title written and written back before the frame: the frame's map gives the row it had.
        let back = fixture.mapped {
            fixture.source.cell(woken).title = "other"
            fixture.source.cell(woken).title = "title \(woken.rawValue)"
        }
        #expect(back == [woken: 1], "a write and its undo mapped \(back.values.reduce(0, +)) rows")
        #expect(fixture.patches.isEmpty, "a map that gave an equal row sent a patch")
        fixture.settle()
        #expect(fixture.feed.keyMisses.isEmpty && fixture.missed.isEmpty, "a wake that changed nothing was counted as a miss")
    }

    /// The value every row reads, written with no `changedAll`: each row's observation wakes it and each is a miss
    /// (in a release build none of them would have changed). With `changedAll` none is.
    @Test func anUnnamedWriteToTheValueEveryRowReadsIsAMissForEveryRow() {
        let fixture = Fixture(audits: true), a = Fixture.space("a", 50)
        fixture.show(a)
        fixture.settle()
        fixture.mapped { fixture.source.shared.value = 1 }
        fixture.settle()
        #expect(fixture.feed.keyMisses == Dictionary(uniqueKeysWithValues: a.map { ($0, 1) }), "\(fixture.feed.keyMisses.count) of \(a.count) rows missed")
        #expect(fixture.missed.count == a.count && fixture.patches.count == a.count)
        let named = fixture.mapped {
            fixture.source.shared.value = 2
            fixture.changes.changedAll("x")
        }
        #expect(named.count == a.count && named.values.allSatisfy { $0 == 1 })
        fixture.settle()
        #expect(fixture.missed.count == a.count, "a write named by changedAll was counted as \(fixture.missed.count - a.count) misses")
    }

    // MARK: Convergence and registrations

    /// After `changedAll` and one frame every row is current, and nothing of it is left armed or scheduled: the next
    /// named change maps exactly one row. Audited, each row's observation fired once and was armed once again, so a
    /// later write to the shared value still wakes each row once (not twice: no registration piled up).
    @Test(arguments: [false, true]) func afterChangedAllEveryRowIsCurrentAndOneNameMapsOneRow(audits: Bool) {
        let fixture = Fixture(audits: audits), a = Fixture.space("a"), changed = a[77]
        fixture.show(a)
        fixture.settle()
        for id in a { fixture.source.cell(id).title = "second \(id.rawValue)" }
        fixture.source.shared.value = 1
        let all = fixture.mapped { fixture.changes.changedAll("x") }
        #expect(all.count == a.count && all.values.allSatisfy { $0 == 1 }, "changedAll mapped \(all.values.reduce(0, +)) rows of \(a.count)")
        #expect(fixture.pending == 0, "changedAll left work for a second frame")
        let rows = fixture.show(a)
        fixture.settle()
        let old = rows.filter { $0.title != fixture.title($0.id) }
        #expect(old.isEmpty, "\(old.count) rows are not current one frame after changedAll")
        #expect(fixture.mapCount == a.count * 2, "the pass after changedAll mapped \(fixture.mapCount - a.count * 2) rows again")
        fixture.expectNoMisses()
        let one = fixture.mapped {
            fixture.source.cell(changed).title = "third"
            fixture.changes.changed(changed.rawValue)
        }
        #expect(one == [changed: 1], "one name after changedAll mapped \(one.values.reduce(0, +)) rows in \(one.count) workspaces")
        #expect(fixture.pending == 0)
        // Frames with no write map nothing.
        #expect(fixture.mapped({}).isEmpty && fixture.mapped({}).isEmpty)
        guard audits else { return }
        let woken = fixture.mapped { fixture.source.shared.value = 2 }
        #expect(woken.count == a.count && woken.values.allSatisfy { $0 == 1 }, "a shared write woke \(woken.values.reduce(0, +)) maps for \(a.count) rows")
    }

    /// A feed the window closed (`reset`) maps nothing for a name or for all.
    @Test(arguments: [false, true]) func aResetFeedMapsNothing(audits: Bool) {
        let fixture = Fixture(audits: audits), a = Fixture.space("a", 20)
        fixture.show(a)
        fixture.settle()
        fixture.feed.reset()
        let mapped = fixture.mapped {
            fixture.changes.changed(a[3].rawValue)
            fixture.changes.changedAll("x")
        }
        fixture.settle()
        #expect(mapped.isEmpty && fixture.patches.isEmpty, "a feed that was reset mapped \(mapped.count) rows")
        #expect(fixture.changes.hearerCount == 0, "a feed that was reset still hears")
        fixture.expectNoMisses()
    }
}
