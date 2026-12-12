import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// The list under a lifted open group's card, in the frame the card lifts. User, 2026-12-08: "dragging an open group
/// has improved but there is still a considerable delay before the drag follows my cursor for the first time"
/// (spelling corrected). On a film of a build with the cut card the list under the card stood empty in the card's
/// first frame, and its rows then faded in. Each row the lift brought into the window took a view at no opacity and
/// faded in, or waited frames for one, while the views that drew that part of the window a frame before, the
/// group's own, were all moved onto the card, which is cut and shows three of them.
/// The rows a lift brings in now take those views and are whole in the lift's turn, and the card gets the rows past
/// its cut after the frames that follow, for its landing: a parked view each while one waits, else one made a frame.
/// A landed card's row views park, so a drag after the first finds them and makes none.
/// Counts and identities, not times: they never flake. Prints `LIFT-ROWS-THERE` lines.
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(5))) struct SidebarLiftRowsThereTests {
    /// An open group that fills a 600 pt window, loose workspaces under it; no view parked, no spare made.
    typealias Look = SidebarDragLookRowReuseTests
    /// An open group under one loose workspace in a 900 pt window, with the frames that follow run one at a time.
    typealias Rig = SidebarGroupLiftRowViewsTests

    /// The row views a lifted group's card holds.
    static func cardRows(_ block: SidebarLiftBlockView) -> Int { block.subviews.filter { $0 is SidebarRowView }.count }

    @Test func theRowsALiftBringsInAreWholeInItsTurnInViewsThatDrewTheLiftedRows() throws {
        let (sidebar, window) = Look.make(members: 40, under: 80)
        defer { window.close() }
        let list = sidebar.list
        let before = list.rowViews
        let drew = Set(before.values.map(ObjectIdentifier.init))
        let made = SidebarPerfCounters.count(.rowViewsMade)
        try Look.lift(list)
        defer { Look.end(list) }
        let nowMade = SidebarPerfCounters.count(.rowViewsMade) - made
        let entered = Look.reached(list).filter { before[$0.key] == nil }
        try #require(entered.count >= 8, "the lift brought only \(entered.count) rows into the window")
        var whole = 0, handed = 0
        for row in entered {
            let view = try #require(list.rowViews[row.key], "\(row.key) came into the window and has no view in the lift's turn")
            if drew.contains(ObjectIdentifier(view)) { handed += 1 }
            if view.alphaValue == 1, view.layer?.animation(forKey: "opacity") == nil { whole += 1 }
            #expect(view.key == row.key && view.superview === list && !view.isHidden, "\(row.key)'s view does not show in the list")
            #expect(view.frame == list.drawnFrame(for: row), "\(row.key)'s view is at \(view.frame), its slot is \(list.drawnFrame(for: row))")
        }
        print("LIFT-ROWS-THERE entered=\(entered.count) whole in the turn=\(whole) in a view that drew a lifted row=\(handed) "
            + "row views made in the turn=\(nowMade)")
        #expect(whole == entered.count, "\(entered.count - whole) of the \(entered.count) rows that came in are not whole in the lift's turn")
        #expect(handed == entered.count, "\(entered.count - handed) of the \(entered.count) rows that came in are not in a view that drew a lifted row")
        #expect(nowMade == 0, "the lift's turn made \(nowMade) row views")
    }

    /// A lifted row whose view went to a row that came in is hidden and has no view in the lift's turn, as a row
    /// whose view the card took: the list is owed one for it (`SidebarLiftBlockView.owed`).
    @Test func aLiftedRowWhoseViewWasHandedOnIsOwedOne() throws {
        let (sidebar, window) = Look.make(members: 40, under: 80)
        defer { window.close() }
        let list = sidebar.list
        let before = list.rowViews
        try Look.lift(list)
        defer { Look.end(list) }
        let drag = try #require(list.drag, "no drag is held")
        let owed = try #require(drag.liftBlock?.owed, "the lifted group's card has no block of rows")
        let entered = Look.reached(list).filter { before[$0.key] == nil }
        print("LIFT-ROWS-THERE owed=\(owed.count) entered=\(entered.count) the card shows=\(SidebarListLift.cardRows)")
        #expect(owed.count >= entered.count, "\(owed.count) lifted rows are owed a view, \(entered.count) rows came in")
        #expect(Set(owed).count == owed.count, "a lifted row is owed a view twice")
        for key in owed {
            #expect(drag.hiddenKeys.contains(key) && list.suppressed.contains(key), "\(key) is owed a view and is no lifted row")
            #expect(list.rowViews[key] == nil, "\(key) is owed a view and has one")
        }
    }

    @Test func theCardTakesTheRowsItsCutShowsAndGetsTheOthersOneACommittedFrame() throws {
        let h = Rig.make(members: 400)
        defer { h.window.close() }
        let drag = try Rig.lift(h)
        defer { Rig.end(h) }
        let block = try #require(drag.liftBlock, "the lifted group's card has no block of rows")
        let atLift = Self.cardRows(block)
        #expect(atLift == SidebarListLift.cardRows, "the card holds \(atLift) rows in the lift's turn, its cut shows \(SidebarListLift.cardRows)")
        var frames = 0
        while frames < 300 {
            let had = Self.cardRows(block), made = SidebarPerfCounters.count(.rowViewsMade)
            guard h.frames.next() else { break }
            frames += 1
            let got = Self.cardRows(block) - had, nowMade = SidebarPerfCounters.count(.rowViewsMade) - made
            #expect(got <= 1, "frame \(frames) gave the card \(got) rows")
            #expect(nowMade <= 1, "frame \(frames) made \(nowMade) row views")
        }
        let depth = SidebarListLift.landingDepth(h.list)
        print("LIFT-ROWS-THERE card rows at the lift=\(atLift) after \(frames) frames=\(Self.cardRows(block)) landing depth=\(depth)")
        #expect(Self.cardRows(block) >= 10, "the card holds \(Self.cardRows(block)) rows for its landing after \(frames) frames")
        #expect(!block.waits(above: depth), "a row a landing shows still waits for its view after \(frames) frames")
        #expect(drag.liftBlock?.owed.isEmpty == true, "lifted rows are still owed a view after \(frames) frames")
    }

    /// The row views on a group's card went with the card when it landed: every drag of an open group made the
    /// card's rows again, a frame at a time while it was held, and a drop sooner than that made the rest in its own
    /// turn. They park now. A second drag's card takes them, several a frame, and the drag makes no row view.
    @Test func aSecondDragsCardTakesTheRowViewsTheFirstOnesLeft() throws {
        let h = Rig.make(members: 400)
        defer { h.window.close() }
        _ = try Rig.lift(h)
        var frames = 0
        while frames < 300, h.frames.next() { frames += 1 }
        Rig.end(h)
        while frames < 600, h.frames.next() { frames += 1 } // what the landing left for the frames after it
        let parked = h.list.rowPool.parkedWorkspaceRows
        let made = SidebarPerfCounters.count(.rowViewsMade)
        let drag = try Rig.lift(h)
        defer { Rig.end(h) }
        let block = try #require(drag.liftBlock, "the lifted group's card has no block of rows")
        var most = 0, turns = 0
        while turns < 300 {
            let had = Self.cardRows(block)
            guard h.frames.next() else { break }
            turns += 1
            most = max(most, Self.cardRows(block) - had)
        }
        let nowMade = SidebarPerfCounters.count(.rowViewsMade) - made
        print("LIFT-ROWS-THERE second drag: parked before it=\(parked) row views made=\(nowMade) card rows=\(Self.cardRows(block)) "
            + "after \(turns) frames, most in one frame=\(most)")
        #expect(parked >= 10, "the first drag's card left \(parked) workspace row views parked")
        #expect(nowMade == 0, "the second drag made \(nowMade) row views")
        #expect(most > 1 && most <= SidebarListView.cardRowsPerFrame, "a frame gave the second card \(most) rows at most")
        #expect(!block.waits(above: SidebarListLift.landingDepth(h.list)), "a row a landing shows still waits after \(turns) frames")
    }
}
