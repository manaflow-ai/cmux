import CmuxNextSidebar
import Observation
import Testing

/// Hang 38be7226a4: 2.4 s on the main thread in `SidebarRowFeed.map`, cancelling row observations
/// (`ObservationTracking.cancel` < `ObservationRegistrar.Context.cancel` < `Set.remove`). A value every row's mapping
/// reads marks every row dirty at once, and the one flush that followed mapped them all in one frame: each map drops
/// its row's last observation and arms a new one, so the frame's cost grew with the rows of the window. A flush maps
/// at most ``SidebarRowFeed/flushRowBudget`` rows; the next frames map the rest. These tests count maps per frame at
/// two window sizes: before the budget, one frame mapped every row (100 and 1600).
@MainActor @Suite struct SidebarRowFeedFlushBudgetTests {
    static let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)

    /// Read by every row (a setting all rows show).
    @Observable final class Shared { var theme = 0 }
    /// Read by one row (its title).
    @Observable final class Cell {
        var title: String
        init(_ title: String) { self.title = title }
    }

    @MainActor final class Fixture {
        final class Frames { var work: [@MainActor @Sendable () -> Void] = [] }
        let frames = Frames()
        let shared = Shared()
        let ids: [WorkspaceID]
        let cells: [WorkspaceID: Cell]
        private(set) var feed: SidebarRowFeed!
        private(set) var maps = 0
        private(set) var patched: [WorkspaceID: SidebarWorkspace] = [:]

        init(rows: Int) {
            ids = (0..<rows).map { WorkspaceID("w\($0)") }
            cells = Dictionary(uniqueKeysWithValues: ids.map { ($0, Cell("title \($0.rawValue)")) })
            let frames = frames
            feed = SidebarRowFeed(schedule: { frames.work.append($0) })
            feed.onChange = { [unowned self] rows in for row in rows { self.patched[row.id] = row } }
        }

        /// The structural pass and its fill: every row named, the new ones mapped.
        @discardableResult func show() -> [SidebarWorkspace] {
            feed.beginPass(inputs: 0)
            let shared = shared
            let rows = ids.map { id in
                feed.row(id, machine: .local) { [unowned self] in
                    self.maps += 1
                    return SidebarWorkspace(id: id, machineID: .local, title: "\(self.cells[id]?.title ?? "") theme \(shared.theme)")
                }
            }
            return feed.fill([SidebarSection(kind: .machine(SidebarRowFeedFlushBudgetTests.machine), nodes: rows.map { .workspace($0) })])
                .flatMap(\.workspaces)
        }

        /// One display frame: the work scheduled before it ran (work it schedules runs in the next frame). The rows it mapped.
        @discardableResult func frame() -> Int {
            let before = maps, work = frames.work
            frames.work.removeAll()
            for item in work { item() }
            return maps - before
        }

        /// Frames until no work is left (a bound guards a feed that never settles): the rows each frame mapped.
        func settle() -> [Int] {
            var perFrame: [Int] = []
            while !frames.work.isEmpty, perFrame.count < 1_000 { perFrame.append(frame()) }
            return perFrame
        }
    }

    @Test(arguments: [100, 1600]) func aChangeEveryRowReadsMapsAtMostTheBudgetPerFrame(rows: Int) {
        let fixture = Fixture(rows: rows), budget = SidebarRowFeed.flushRowBudget
        fixture.show()
        _ = fixture.settle()
        let before = fixture.maps
        #expect(before == rows)
        fixture.shared.theme = 1
        let perFrame = fixture.settle()
        #expect(perFrame.allSatisfy { $0 <= budget }, "\(rows) rows: a frame mapped \(perFrame.max() ?? 0) rows, over the budget of \(budget)")
        #expect(perFrame.count == (rows + budget - 1) / budget, "\(rows) rows took \(perFrame.count) frames")
        #expect(fixture.maps - before == rows, "\(rows) rows: \(fixture.maps - before) maps for one change every row reads")
        #expect(fixture.ids.allSatisfy { fixture.patched[$0]?.title.hasSuffix("theme 1") == true }, "a row never showed the change")
        // Every row is observed again, once: the next change maps each row once more.
        fixture.shared.theme = 2
        _ = fixture.settle()
        #expect(fixture.maps - before == 2 * rows)
        #expect(fixture.ids.allSatisfy { fixture.patched[$0]?.title.hasSuffix("theme 2") == true })
    }

    /// One row's change maps that row only, whatever the window holds.
    @Test(arguments: [100, 1600]) func oneRowsChangeMapsOneRow(rows: Int) {
        let fixture = Fixture(rows: rows)
        fixture.show()
        _ = fixture.settle()
        fixture.cells[fixture.ids[rows / 2]]?.title = "ticked"
        #expect(fixture.settle() == [1])
        #expect(fixture.patched[fixture.ids[rows / 2]]?.title == "ticked theme 0")
    }

    /// A row changed again while it waits behind the budget maps once, and a pass that names it meanwhile gets its
    /// last row (the flush patches it).
    @Test func aRowWaitingBehindTheBudgetMapsOnce() {
        let rows = 3 * SidebarRowFeed.flushRowBudget, fixture = Fixture(rows: rows)
        fixture.show()
        _ = fixture.settle()
        let before = fixture.maps, last = fixture.ids[rows - 1]
        fixture.shared.theme = 1
        #expect(fixture.frame() == SidebarRowFeed.flushRowBudget)
        fixture.cells[last]?.title = "late" // already dirty: it hears nothing more
        #expect(fixture.show().first { $0.id == last }?.title == "title \(last.rawValue) theme 0")
        _ = fixture.settle()
        #expect(fixture.maps - before == rows)
        #expect(fixture.patched[last]?.title == "late theme 1")
    }
}
