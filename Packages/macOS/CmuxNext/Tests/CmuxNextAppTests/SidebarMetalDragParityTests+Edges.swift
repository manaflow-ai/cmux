import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// The drag cases at the list's edges, on both lists: autoscroll down and up, a filtered list, a row carried across a
/// collapsed group, and the pinned rows (which reorder among the pinned and never pin or unpin by a drag).
extension SidebarMetalDragParityTests {
    /// One autoscroll frame as `SidebarDragAutoscroll.tick` moves the clip at a 120 Hz frame, then the drag follows.
    static func autoscrollTick(_ run: Run) {
        guard let point = run.list.drag?.lastWindowPoint else { return }
        let velocity = run.list.autoscroll.velocity(windowPoint: point)
        let clip = run.scroll.contentView
        let maxY = max(0, run.list.frame.height - clip.bounds.height)
        run.scroll(toY: min(max(clip.bounds.minY + velocity / 120, 0), maxY))
        run.list.updateDrag(windowPoint: point)
        run.list.metal?.flush()
    }

    @Test func aRowHeldAtTheBottomEdgeAutoscrollsDown() throws {
        try Self.both("autoscroll down", height: 220) { run in
            let row = try run.row(Self.ws("w2"))
            let edge = run.scroll.contentView.bounds.maxY - 3
            try run.drag(Self.ws("w2")) { _ in edge - (row.y + row.height / 2) }
            #expect(run.list.autoscroll.velocity(windowPoint: run.list.drag?.lastWindowPoint ?? .zero) > 0,
                    "the pointer at the bottom edge does not scroll the list down")
            for _ in 0..<90 { Self.autoscrollTick(run) }
            #expect(run.scroll.contentView.bounds.minY > 100, "the list did not scroll down under the carried row")
            run.drop()
            #expect(run.drops.count == 1)
        }
    }

    @Test func aRowHeldAtTheTopEdgeAutoscrollsUp() throws {
        try Self.both("autoscroll up", height: 220) { run in
            run.scroll(toY: max(0, run.list.frame.height - run.scroll.contentView.bounds.height))
            let bottom = run.scroll.contentView.bounds.maxY
            let key = try #require(run.list.displayed.rows.last { $0.y + $0.height <= bottom - 4 && $0.key.isWorkspaceRow }?.key)
            let row = try run.row(key)
            let edge = run.scroll.contentView.bounds.minY + 3
            try run.drag(key) { _ in edge - (row.y + row.height / 2) }
            for _ in 0..<90 { Self.autoscrollTick(run) }
            #expect(run.scroll.contentView.bounds.minY < bottom - 300, "the list did not scroll up under the carried row")
            run.drop()
            #expect(run.drops.count == 1)
        }
    }

    @Test func aRowReordersInAFilteredList() throws {
        try Self.both("filtered") { run in
            let all = run.rows.count
            run.list.model.filterText = "w"
            run.list.reload(animated: false)
            run.list.metal?.flush()
            #expect(run.rows.count < all, "the filter hid no row")
            let w4 = try run.row(Self.ws("w4"))
            try run.drag(Self.ws("w2")) { card in w4.y + w4.height / 2 + 2 - card.maxY }
            run.drop()
            #expect(run.drops.count == 1)
        }
    }

    @Test func aRowCarriedAcrossACollapsedGroup() throws {
        try Self.both("across a collapsed group", height: 420) { run in
            let w4 = try run.row(Self.ws("w4"))
            try run.drag(Self.ws("w3")) { card in w4.y + w4.height / 2 + 2 - card.maxY }
            run.drop()
            #expect(run.drops.count == 1)
        }
    }

    /// The pinned block's first workspace dragged past the second (`SidebarPinnedRowEdgeReorderTests`'s case), with
    /// the list in a scroll view so the Metal list can take it: the same one drop among the pinned on both lists.
    @Test func aPinnedWorkspaceReordersAmongThePinnedOnBothLists() throws {
        typealias Pinned = SidebarPinnedRowEdgeReorderTests
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        var sent: [String] = []
        for metal in [false, true] {
            let h = SidebarHomePinnedDragHarness()
            defer { h.close() }
            Self.scrolled(h.list, metal: metal)
            #expect((h.list.metal != nil) == metal, "pinned: the Metal list is \(metal ? "missing" : "attached")")
            let first = try Pinned.frame(h, 0), third = try Pinned.frame(h, 2)
            try Pinned.drag(h, pin: 0, by: third.midY - 2 - first.maxY)
            h.list.metal?.flush()
            #expect(Pinned.place(h, moved: 0) == 1, "pinned (\(metal ? "Metal" : "views")): \(Pinned.sent(h))")
            sent.append(Pinned.sent(h))
        }
        #expect(sent[0] == sent[1], "pinned: drops differ, views \(sent[0]) vs Metal \(sent[1])")
    }

    /// Moves `list` from its window's root into a scroll view of the same frame, on the Metal list or not.
    static func scrolled(_ list: SidebarListView, metal: Bool) {
        guard let root = list.superview else { return }
        let scroll = NSScrollView(frame: root.bounds)
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        list.removeFromSuperview()
        scroll.documentView = list
        root.addSubview(scroll)
        SidebarMetalList.force(list, metal)
        list.fitToClip()
        list.reload(animated: false)
        list.layoutSubtreeIfNeeded()
        for region in list.blockRegions { region.itemViews.values.forEach { $0.layoutSubtreeIfNeeded() } }
        list.metal?.flush()
    }
}

private extension SidebarRowKey {
    var isWorkspaceRow: Bool {
        if case .workspace = self { return true }
        return false
    }
}
