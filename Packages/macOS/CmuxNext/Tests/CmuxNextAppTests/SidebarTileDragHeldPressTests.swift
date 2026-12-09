import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// User report, 2026-12-08: a pinned workspace's card sometimes stopped following the pointer partway through a drag.
///
/// A tile's drag is the list's one drag, but AppKit sends the press's moves and its release to the tile's own view
/// (`SidebarListView+HeldPress`). A tile alone in its block (the one pinned row, or one alone in a run between two
/// pinned groups) leaves the block empty while its card is over another place, so the block's row is out of the list's
/// look. A reload under the drag (a chat's turn changes a row) recycled that row: hidden, its tile got no more of the
/// press. The card stood where the last move left it and the release ended as a cancel, so the drop was lost too.
/// A long list that scrolled the tile's block out of reach under the drag parked the row the same way.
///
/// The real list with Home's block, the Pinned block and three list rows (`SidebarHomePinnedDragHarness`). Every
/// event goes through the window (`sendEvent`), as a person's does: the press to the view under the point, each drag
/// and the release to the view that took the press. A direct `tile.mouseDragged(with:)` reaches the tile whatever
/// became of it, and shows nothing of a press AppKit stopped sending.
@MainActor @Suite(.serialized, .closesItsWindows)
struct SidebarTileDragHeldPressTests {
    typealias Harness = SidebarHomePinnedDragHarness

    /// Pinned's block row in the list.
    static let pinned = SidebarRowKey.block(SidebarDocStore.pinnedSection)

    init() { Motion.reduceMotionOverride = true }

    /// A held drag of a block's row: its view, the block row that holds it, and the pointer (window coordinates).
    struct Carried {
        let tile: SidebarItemRowView
        let owner: SidebarBlockRowView
        var point: NSPoint
    }

    /// Gives the model the document the blocks draw: a held tile drag checks itself against it at every reload
    /// (`SidebarListDrag.isValid`), and one the document does not hold is cancelled.
    static func giveDocument(_ h: Harness) throws {
        let blocks = try #require(h.list.blocks)
        let top = try #require(blocks.sections[SidebarLayoutDocument.topSectionID.rawValue])
        let pins = try #require(blocks.sections[SidebarDocStore.pinnedSection])
        h.list.model.layout = SidebarLayoutDocument(sections: [top, pins])
    }

    /// Leaves Pinned its first row alone, as the one pinned row of a list is; returns it.
    static func leaveOnePin(_ h: Harness) throws -> LayoutItem {
        var blocks = try #require(h.list.blocks)
        let first = try #require(blocks.sections[SidebarDocStore.pinnedSection]?.items.first)
        blocks.sections[SidebarDocStore.pinnedSection] = SidebarLayoutDocument.pinnedSection(items: [first])
        h.list.blocks = blocks
        try giveDocument(h)
        h.settle()
        return first
    }

    /// Presses `tile` at its centre through the window; returns the point (window coordinates, y grows up).
    static func press(_ h: Harness, _ tile: SidebarItemRowView) throws -> NSPoint {
        let point = tile.convert(NSPoint(x: tile.bounds.midX, y: tile.bounds.midY), to: nil)
        let root = try #require(h.window.contentView)
        let frame = root.superview ?? root
        let hit = frame.hitTest(frame.convert(point, from: nil))
        try #require(hit?.isDescendant(of: tile) == true, "the press reaches \(String(describing: hit)), not the pinned row")
        h.window.sendEvent(try h.mouse(.leftMouseDown, at: point))
        return point
    }

    /// Moves the held pointer `distance` points down the list, in drags of 4 pt at most.
    static func move(_ h: Harness, _ point: inout NSPoint, down distance: CGFloat) throws {
        var left = distance
        while left > 0 {
            let step = min(4, left)
            left -= step
            point.y -= step
            h.window.sendEvent(try h.mouse(.leftMouseDragged, at: point))
        }
    }

    /// How far the card's top is from where the pointer holds it (list points): 0 while the card follows.
    static func lag(_ h: Harness, _ point: NSPoint) throws -> CGFloat {
        let drag = try #require(h.list.drag, "no drag is held")
        let card = h.list.convert(drag.lift.frame, from: drag.lift.superview)
        return abs(card.minY - (h.list.convert(point, from: nil).y - drag.grabOffsetY))
    }

    /// Pinned's one row pressed and carried down until its drop is the list's: Pinned then draws no item and no gap,
    /// so its block row is out of the list's look while the row's view still holds the press.
    static func carryOutOfItsBlock(_ h: Harness) throws -> Carried {
        let item = try leaveOnePin(h)
        let tile = try h.item(item.id)
        let owner = try #require(h.list.rowViews[pinned] as? SidebarBlockRowView, "Pinned draws no block row")
        try #require(tile.isDescendant(of: owner), "the pinned row is not drawn in Pinned's block row")
        var point = try press(h, tile)
        var steps = 0
        while h.list.drag?.docTarget?.section != Harness.machineSection, steps < 80 {
            try move(h, &point, down: 4)
            steps += 1
        }
        // One move more. This harness's list has no scroll view, so it is as tall as its rows, held at the window's
        // bottom: the move that took Pinned's block out of the look made the list shorter by that block, under the
        // pointer, after it had placed the card. The app's list is a scroll view's document: its top stands when its
        // height changes. The next move places the card where the list is now.
        try move(h, &point, down: 4)
        let drag = try #require(h.list.drag, "the pinned row did not lift through the window's own events")
        try #require(drag.tileRegion === owner.region, "the drag's press is not held in Pinned's block row")
        try #require(drag.docTarget?.section == Harness.machineSection, "the card never reached the list: \(String(describing: drag.docTarget))")
        try #require(h.list.displayed.row(for: pinned) == nil, "Pinned still draws its block with its one row carried into the list")
        #expect(h.list.rowViews[pinned] === owner, "the lift alone took the block row from the list's rows")
        let off = try lag(h, point)
        #expect(off < 0.5, "the card stands \(off) pt from the pointer before any reload")
        return Carried(tile: tile, owner: owner, point: point)
    }

    /// A change of rows nobody asked for, as the sidebar's observation shows it (`showModelChange`): under a held drag
    /// it reloads the list at once. A row that reload takes out fades before it is parked, on a later turn.
    static func reloadUnderTheDrag(_ h: Harness) {
        let before = h.list.reloads
        #expect(h.list.showModelChange(animates: false), "the change waited: nothing reloaded under the drag")
        #expect(h.list.reloads == before &+ 1, "the change did not reload the list")
        #expect(h.list.drag != nil, "the reload ended the drag")
        let deadline = Date().addingTimeInterval(2)
        while !h.list.fadingRows.isEmpty, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// The block row that holds the press is still the list's and shown to AppKit, and the next moves move the card.
    static func expectStillFollows(_ h: Harness, _ carried: inout Carried, _ when: String) throws {
        #expect(h.list.rowViews[pinned] === carried.owner, "\(when): the block row that holds the press left the list's rows")
        #expect(carried.owner.superview === h.list && !carried.owner.isHidden, "\(when): the block row that holds the press was parked")
        #expect(!carried.tile.isHiddenOrHasHiddenAncestor && carried.tile.window === h.window,
                "\(when): the pressed row's view is hidden: AppKit sends a hidden view no more of its press")
        for step in 1...3 {
            try move(h, &carried.point, down: 4)
            let off = try lag(h, carried.point)
            #expect(off < 0.5, "\(when): the card stands \(off) pt from the pointer after move \(step)")
        }
    }

    /// The block rows the list shows that stand for no row of its layout: a row a drag kept and its end forgot.
    static func ghosts(_ h: Harness) -> [String] {
        h.list.subviews.compactMap { $0 as? SidebarBlockRowView }
            .filter { !$0.isHidden && (h.list.rowViews[$0.key] !== $0 || h.list.displayed.row(for: $0.key) == nil) }
            .map { "\($0.key)" }
    }

    /// The report: a row alone in Pinned is carried into the list, a row change reloads the list, and the card still
    /// follows; the release then files the one move. The row is a pinned link: this harness's table takes every drop,
    /// and a pinned workspace never leaves Pinned (`drag_begin`'s pin tier), so the drop-out tests drag links.
    @Test func aLoneRowsCardFollowsAndItsReleaseDropsAfterAReloadUnderTheDrag() throws {
        defer { Motion.reduceMotionOverride = nil }
        let h = Harness(pinsAreLinks: true)
        defer { h.close() }
        var carried = try Self.carryOutOfItsBlock(h)
        Self.reloadUnderTheDrag(h)
        try Self.expectStillFollows(h, &carried, "after a reload under the drag")
        // A second change, as a turn makes one after another.
        Self.reloadUnderTheDrag(h)
        try Self.expectStillFollows(h, &carried, "after a second reload under the drag")

        h.window.sendEvent(try h.mouse(.leftMouseUp, at: carried.point))
        #expect(h.list.drag == nil, "the release did not reach the list: the drag is still held")
        #expect(!h.list.ownsHeldPress(carried.owner), "the block row is still kept after the drag ended")
        let sent = h.drops.map { "\($0.0) -> \($0.1)" }
        #expect(h.drops.count == 1 && h.drops.first?.1.section == Harness.machineSection, "the release filed no move into the list: \(sent)")
        h.finishFlights()
        h.expectEveryRowAtRest("after a lone pinned row dropped into the list under reloads")
        #expect(Self.ghosts(h).isEmpty, "block rows stay in the list for no row of it: \(Self.ghosts(h))")

        // The move lands: Pinned holds no item, so its block row leaves by the list's own rule, as any row does.
        var blocks = try #require(h.list.blocks)
        blocks.sections[SidebarDocStore.pinnedSection] = SidebarLayoutDocument.pinnedSection(items: [])
        h.list.blocks = blocks
        try Self.giveDocument(h)
        h.settle()
        #expect(h.list.rowViews[Self.pinned] == nil, "the emptied block's row is still one of the list's rows")
        #expect(Self.ghosts(h).isEmpty, "the emptied block's row stays in the list after the drag: \(Self.ghosts(h))")
    }

    /// The same drag of a pinned workspace, cancelled after the reload (Escape): the card goes home and every row is
    /// at rest, the kept block row shown again with its row in it.
    @Test func aLoneWorkspacesCardFollowsAfterAReloadAndEscapeTakesItHome() throws {
        defer { Motion.reduceMotionOverride = nil }
        let h = Harness()
        defer { h.close() }
        var carried = try Self.carryOutOfItsBlock(h)
        Self.reloadUnderTheDrag(h)
        try Self.expectStillFollows(h, &carried, "after a reload under the drag")

        h.list.keyDown(with: try h.escape())
        #expect(h.list.drag == nil, "Escape did not end the drag")
        #expect(!h.list.ownsHeldPress(carried.owner), "the block row is still kept after the drag ended")
        h.finishFlights()
        #expect(h.drops.isEmpty, "a cancelled drag sent a move: \(h.drops.map { "\($0.0) -> \($0.1)" })")
        h.expectEveryRowAtRest("after a lone pinned workspace's drag was cancelled under a reload")
        #expect(h.list.rowViews[Self.pinned] === carried.owner && carried.tile.isDescendant(of: h.list),
                "the pinned row is not back in its block row")
        #expect(Self.ghosts(h).isEmpty, "block rows stay in the list for no row of it: \(Self.ghosts(h))")
    }

    /// The same fault by another way: a long list scrolls under the held drag (its autoscroll) until the block the row
    /// came from is out of reach, and the scroll's prune parks the rows there. The block still draws its other rows,
    /// so its row is in the layout; it keeps its view all the same, and the card follows.
    @Test func aRowsCardFollowsWhenTheListScrollsItsBlockOutOfReach() throws {
        defer { Motion.reduceMotionOverride = nil }
        let h = Harness()
        defer { h.close() }
        try Self.giveDocument(h)
        let tile = try h.item(Harness.pins[1].id)
        let owner = try #require(h.list.rowViews[Self.pinned] as? SidebarBlockRowView, "Pinned draws no block row")
        var point = try Self.press(h, tile)
        try Self.move(h, &point, down: 12)
        try #require(h.list.drag?.tileRegion === owner.region, "the pinned row did not lift through the window's own events")
        try #require(h.list.displayed.row(for: Self.pinned) != nil, "Pinned draws no block with two rows left in it")
        var carried = Carried(tile: tile, owner: owner, point: point)

        // The rows in reach are far below now, as after a long scroll (a list with no scroll view draws the rows of
        // `pageViewport`): the scroll's own pass realizes the rows there and parks the ones out of reach.
        h.list.pageViewport = NSRect(x: 0, y: h.list.bounds.maxY + 4000, width: h.list.bounds.width, height: 200)
        h.list.realizeVisibleRows()
        #expect(h.list.rowViews[.workspace(Harness.loose[0])] == nil, "the scroll parked no row: the fixture's rows are still in reach")
        try Self.expectStillFollows(h, &carried, "with the block scrolled out of reach")

        h.list.pageViewport = nil
        h.window.sendEvent(try h.mouse(.leftMouseUp, at: carried.point))
        #expect(h.list.drag == nil, "the release did not reach the list: the drag is still held")
        h.finishFlights()
        h.expectEveryRowAtRest("after a pinned row released with its block scrolled out of reach and back")
        #expect(Self.ghosts(h).isEmpty, "block rows stay in the list for no row of it: \(Self.ghosts(h))")
    }
}
