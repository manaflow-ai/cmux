import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// When the rows a held drag's look brings into the window get their views. User 2026-12-08: "an open wrokpascse
/// group (Espeically a large one) takes considerably logner fo rintial darg movement". A lifted group's card is cut
/// to its header and three rows, so the rows under a tall group come into the window in the lift's own turn, and the
/// look made a row view for each that found none waiting: a page of them, in the turn the card should start to move
/// in. A held drag's look now makes no workspace row view in the pointer's turn: the rows that find no view waiting
/// get theirs after the frames that follow, two a frame, the ones on screen first, from the bottom up.
/// A group's lift hands the rows it brings in the views of the lifted rows its card does not show
/// (`SidebarLiftRowsThereTests`), so those rows find one: the rows here are the lift's own with those views taken
/// away again, as rows a look brings in with nothing to hand them.
/// Counts and identities, not times: they never flake. Prints `DRAG-LOOK-PACE` lines.
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(5))) struct SidebarDragLookRowsPaceTests {
    static let group = GroupID("lp-big")

    /// The work the list leaves for after a frame's commit (`SidebarListView.afterFrameCommit`), run by the test one
    /// frame at a time.
    @MainActor final class Frames {
        var waiting: [@MainActor () -> Void] = []

        /// Runs what waited when the frame began (what that leaves waits for the next one); false with nothing to run.
        func next() -> Bool {
            let work = waiting
            waiting = []
            for run in work { run() }
            return !work.isEmpty
        }
    }

    @MainActor struct Harness {
        let sidebar: SidebarView
        let window: NSWindow
        let frames: Frames
        var list: SidebarListView { sidebar.list }

        /// The rows of the shown layout the list's window reaches that no card carries.
        var reached: [SidebarRow] {
            let realize = list.realizationRect()
            return list.displayed.rows.filter { !list.suppressed.contains($0.key) && list.drawnFrame(for: $0).intersects(realize) }
        }

        /// Whether `row` shows in the window itself, not only in the rows the list keeps past its edges.
        func onScreen(_ row: SidebarRow) -> Bool { list.drawnFrame(for: row).intersects(list.visibleRect) }
    }

    /// A sidebar 600 pt tall: one open group of 40 workspaces, then 80 loose ones. The group fills the window and
    /// more, so none of the rows under it has a view until the group lifts. No spare is made (the list's first ask
    /// for one is dropped), and no view is parked, so no row that comes in finds a view waiting. `follow`: whether
    /// frames follow a pass, as in an app whose event loop runs.
    static func make(framesFollow follow: Bool) -> Harness {
        _ = NSApplication.shared
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let big = SidebarGroup(id: group, name: "Big", color: .purple,
                               workspaces: (0..<40).map { SidebarWorkspace(id: WorkspaceID("lp-\($0)"), title: "member \($0)") })
        let loose = (0..<80).map { SidebarNode.workspace(SidebarWorkspace(id: WorkspaceID("lp-under-\($0)"), title: "under \($0)")) }
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: [SidebarNode.group(big)] + loose)],
                                 activeWorkspaceID: nil)
        let sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.list.afterFrameCommit = { _ in }
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 260, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
        window.contentView = root
        sidebar.frame = root.bounds
        root.addSubview(sidebar)
        window.orderFrontRegardless()
        sidebar.layoutSubtreeIfNeeded()
        sidebar.list.reload(animated: false)
        let frames = Frames()
        sidebar.list.afterFrameCommit = { frames.waiting.append($0) }
        sidebar.list.framesFollow = { follow }
        return Harness(sidebar: sidebar, window: window, frames: frames)
    }

    /// Lifts the group by its header, as the pointer's first move past the drag threshold does.
    static func lift(_ list: SidebarListView) throws -> SidebarListDrag {
        let header = try #require(list.displayed.row(for: .group(group)))
        let press = SidebarPress(key: header.key, point: NSPoint(x: 80, y: header.y + header.height / 2))
        list.press = press
        list.beginDrag(press)
        let drag = try #require(list.drag, "the group did not lift")
        try #require(drag.group != nil, "the lift is not a group's")
        return drag
    }

    /// Lifts the group and takes away the views of the rows its lift brought into the window: they stand in the
    /// look with no view, and none waits for them (none is parked and no spare is made). `SidebarListView.showLookRows`
    /// of them is then a look that brings in rows it has no view to hand.
    static func liftAndTakeAway(_ h: Harness) throws -> (drag: SidebarListDrag, entered: [SidebarRow]) {
        let before = Set(h.list.rowViews.keys)
        let drag = try lift(h.list)
        let entered = h.reached.filter { !before.contains($0.key) }
        for row in entered {
            h.list.rowViews.removeValue(forKey: row.key)?.removeFromSuperview()
        }
        return (drag, entered)
    }

    /// Ends the drag as Escape does and lets its card land.
    static func end(_ list: SidebarListView) {
        list.cancelDrag()
        if let landing = list.landing { list.finishLand(landing, then: nil) }
    }

    @Test func aLooksPassGivesNoViewToARowThatFindsNoneWaiting() throws {
        let h = Self.make(framesFollow: true)
        defer { h.window.close() }
        let (drag, entered) = try Self.liftAndTakeAway(h)
        defer { Self.end(h.list) }
        try #require(entered.count >= 8, "the lift brought only \(entered.count) rows into the window")
        let made = SidebarPerfCounters.count(.rowViewsMade)
        h.list.showLookRows(entered)
        let drawn = entered.filter { h.list.rowViews[$0.key] != nil }
        let nowMade = SidebarPerfCounters.count(.rowViewsMade) - made
        print("DRAG-LOOK-PACE look entered=\(entered.count) drawn in the pass=\(drawn.count) row views made in the pass=\(nowMade)")
        #expect(nowMade == 0, "the look's pass made \(nowMade) row views")
        #expect(drawn.isEmpty, "the look's pass drew \(drawn.count) of \(entered.count) rows, with no view waiting for them")
        #expect(drag.lookRowsWait, "the drag does not know rows of its look wait for a view")
        #expect(!h.frames.waiting.isEmpty, "nothing waits for the frame after the look")
    }

    @Test func theFramesThatFollowGiveThemTheirViewsTwoAFrameTheOnesOnScreenFirstFromTheBottomUp() throws {
        let h = Self.make(framesFollow: true)
        defer { h.window.close() }
        let (drag, entered) = try Self.liftAndTakeAway(h)
        defer { Self.end(h.list) }
        try #require(entered.count >= 8, "the lift brought only \(entered.count) rows into the window")
        try #require(entered.contains(where: { h.onScreen($0) }) && entered.contains(where: { !h.onScreen($0) }),
                     "the rows that came in are not both on screen and past the window's edge")
        h.list.showLookRows(entered)
        let waited = entered.filter { h.list.rowViews[$0.key] == nil }.count
        try #require(waited >= 8, "only \(waited) of the \(entered.count) rows wait for a view")
        var frames = 0, lowest = CGFloat.greatestFiniteMagnitude
        while frames < 200, drag.lookRowsWait {
            let waiting = entered.filter { h.list.rowViews[$0.key] == nil }
            let made = SidebarPerfCounters.count(.rowViewsMade)
            guard h.frames.next() else { break }
            frames += 1
            let got = waiting.filter { h.list.rowViews[$0.key] != nil }
            let nowMade = SidebarPerfCounters.count(.rowViewsMade) - made
            #expect(got.count <= SidebarListView.lookRowViewsPerFrame, "frame \(frames) gave \(got.count) rows a view")
            #expect(!got.isEmpty, "frame \(frames) gave no row a view while rows waited")
            #expect(nowMade <= SidebarListView.lookRowViewsPerFrame, "frame \(frames) made \(nowMade) row views")
            let stillOnScreen = entered.filter { h.onScreen($0) && h.list.rowViews[$0.key] == nil }
            if got.contains(where: { !h.onScreen($0) }) {
                #expect(stillOnScreen.isEmpty, "frame \(frames) drew a row past the window's edge while \(stillOnScreen.count) on screen waited")
            }
            for row in got where h.onScreen(row) {
                #expect(row.y <= lowest, "frame \(frames) drew the row at \(row.y) after a row above it (\(lowest))")
            }
            if let top = got.filter({ h.onScreen($0) }).map(\.y).min() { lowest = top }
        }
        print("DRAG-LOOK-PACE frames=\(frames) entered=\(entered.count) waited=\(waited) on screen=\(entered.filter { h.onScreen($0) }.count)")
        #expect(!drag.lookRowsWait, "rows of the look still wait after \(frames) frames")
        #expect(frames >= (waited + 1) / SidebarListView.lookRowViewsPerFrame, "\(waited) rows got their views in \(frames) frames")
        for row in h.reached {
            let view = try #require(h.list.rowViews[row.key], "\(row.key) is in the window and has no view after the frames")
            #expect(view.key == row.key && view.superview === h.list && !view.isHidden, "\(row.key)'s view does not show in the list")
            #expect(view.frame == h.list.drawnFrame(for: row), "\(row.key)'s view is at \(view.frame), its slot is \(h.list.drawnFrame(for: row))")
        }
    }

    /// A view that waits (here: parked for another row) is taken in the look's pass, as before: only making one waits.
    @Test func aRowThatFindsAViewWaitingTakesItInTheLooksPass() throws {
        let h = Self.make(framesFollow: true)
        defer { h.window.close() }
        let parked = (0..<h.list.rowPool.limit).map { index -> SidebarRowView in
            let view = WorkspaceRowView(key: .workspace(WorkspaceID("lp-parked-\(index)")))
            h.list.addSubview(view, positioned: .above, relativeTo: h.list.decorations)
            h.list.recycle(view)
            return view
        }
        let (drag, entered) = try Self.liftAndTakeAway(h)
        defer { Self.end(h.list) }
        try #require(entered.count >= 8, "the lift brought only \(entered.count) rows into the window")
        try #require(entered.count <= parked.count, "\(entered.count) rows came in, \(parked.count) views waited")
        h.list.showLookRows(entered)
        let taken = entered.filter { row in parked.contains { $0 === h.list.rowViews[row.key] } }
        #expect(taken.count == entered.count, "\(entered.count - taken.count) of \(entered.count) rows did not take a view that waited")
        #expect(!drag.lookRowsWait, "rows wait for a frame with a view waiting for each")
    }

    /// Where no frame follows a pass (no event loop runs: nothing would give the rows their views later), the look
    /// draws every row it brings in in its own pass, as before.
    @Test func whereNoFrameFollowsEveryRowIsDrawnInTheLiftsTurn() throws {
        let h = Self.make(framesFollow: false)
        defer { h.window.close() }
        let before = Set(h.list.rowViews.keys)
        let drag = try Self.lift(h.list)
        defer { Self.end(h.list) }
        let rows = h.reached
        try #require(rows.filter { !before.contains($0.key) }.count >= 8, "the lift brought few rows into the window")
        for row in rows {
            let view = try #require(h.list.rowViews[row.key], "\(row.key) is in the window and has no view")
            #expect(view.key == row.key && view.superview === h.list && !view.isHidden, "\(row.key)'s view does not show in the list")
        }
        #expect(!drag.lookRowsWait, "rows wait for a frame that does not come")
    }

    /// A drag that ends before the frames came: the reload that ends it draws every row of the window, and the
    /// frame that was waited for makes no view for a drag that is over.
    @Test func aDragThatEndsBeforeTheFramesLeavesNoRowWithoutAView() throws {
        let h = Self.make(framesFollow: true)
        defer { h.window.close() }
        let (drag, entered) = try Self.liftAndTakeAway(h)
        h.list.showLookRows(entered)
        try #require(drag.lookRowsWait, "no row of the look waits for a view")
        Self.end(h.list)
        for row in h.reached where h.list.rowViews[row.key] == nil {
            Issue.record("\(row.key) is in the window and has no view after the drag ended")
        }
        let made = SidebarPerfCounters.count(.rowViewsMade)
        var frames = 0
        while frames < 10, h.frames.next() { frames += 1 }
        #expect(SidebarPerfCounters.count(.rowViewsMade) == made, "a frame after the drag ended made a row view for it")
        #expect(h.frames.waiting.isEmpty, "the ended drag still asks for frames after \(frames)")
    }
}
