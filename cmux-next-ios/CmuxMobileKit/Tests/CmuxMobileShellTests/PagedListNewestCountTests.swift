#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// The newest-rows indicator counts rows, not arrivals (verify/paged-list.md, "New rows at the newest
/// end"; lib request I9-3): a row that re-sorts to the top again while the reader is away counts once.
/// Home's busy Mac showed "256 new" for 25 conversations.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct PagedListNewestCountTests {
    struct Row: Identifiable, Equatable {
        let id: Int
        var posts = 0
    }

    struct RowView: View {
        let row: Row
        var body: some View {
            Text("Row \(row.id)").frame(maxWidth: .infinity, minHeight: 60, maxHeight: 60, alignment: .leading)
        }
    }

    @MainActor final class Host {
        let window: UIWindow
        let controller: PagedListController<Row, RowView>
        var rows = (0 ..< 100).map { Row(id: $0) }
        var list: PagedListCollectionView { controller.collectionView }

        init() {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let root = UIViewController()
            window.rootViewController = root
            let holder = UIView(frame: CGRect(x: 0, y: 200, width: 402, height: 420))
            root.view.addSubview(holder)
            controller = PagedListController(direction: .down, row: { RowView(row: $0) },
                                             edgeView: { _, _ in AnyView(EmptyView()) })
            controller.animatesNewest = false
            controller.collectionView.frame = holder.bounds
            holder.addSubview(controller.collectionView)
            window.makeKeyAndVisible()
            controller.update(items: rows, edge: .end)
            settle()
        }

        func settle() {
            for _ in 0 ..< 6 {
                list.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }

        /// Scrolls (as a person would, then lets go) so row `id`'s top is at the list's top edge.
        func scroll(toRow id: Int) throws {
            list.tracksInTests = true
            for _ in 0 ..< 3 {
                let index = try #require(rows.firstIndex { $0.id == id })
                let minY = try #require(list.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame.minY)
                list.contentOffset.y = minY - list.adjustedContentInset.top
                settle()
            }
            list.tracksInTests = false
            settle()
        }

        /// Row `id` posts: it moves to the top (Home tells it as a removal and a newest row).
        func post(_ id: Int) throws {
            let index = try #require(rows.firstIndex { $0.id == id })
            var row = rows.remove(at: index)
            row.posts += 1
            rows.insert(row, at: 0)
            controller.update(items: rows, edge: .end)
            settle()
        }

        var unseen: Int { controller.newest.arrived }
    }

    /// Reader away: a row that comes back to the top again and again counts once; another row counts
    /// once more; back at the newest end and away again, every row counts afresh.
    @Test func aRowThatArrivesAgainCountsOnce() throws {
        let host = Host()
        defer { host.window.isHidden = true }
        try host.scroll(toRow: 40)
        #expect(!host.controller.followsNewest, "the reader is away from the newest end")

        try host.post(50)
        #expect(host.unseen == 1)
        // Row 50 arrives 5 times in all, row 60 between them (each time 50 is not on top any more).
        for _ in 0 ..< 4 {
            try host.post(60)
            try host.post(50)
        }
        #expect(host.unseen == 2, "rows 50 and 60 counted \(host.unseen)")
        try host.post(70)
        #expect(host.unseen == 3, "a third row counted \(host.unseen)")

        // Back at the newest end: the count goes back to 0. Away again: row 50 is new again.
        host.controller.newest.jump()
        host.settle()
        #expect(host.unseen == 0)
        try host.scroll(toRow: 40)
        try host.post(50)
        try host.post(60)
        try host.post(50)
        #expect(host.unseen == 2, "after coming back, rows 50 and 60 counted \(host.unseen)")
    }

    /// Rows held under a resting finger at the newest end count once each when a drag starts, with
    /// none counted twice against the rows counted before.
    @Test func rowsHeldUnderAFingerCountOnce() throws {
        let host = Host()
        defer { host.window.isHidden = true }
        let probe = PagedListProbe()
        var held = 0
        probe.held = { held += $0 }
        host.controller.probe = probe
        // A finger rests on the list at its newest end.
        host.list.tracksInTests = true
        try host.post(50)
        try host.post(60)
        try host.post(50)
        #expect(host.unseen == 0, "rows held for the finger are not counted yet")
        // The hold and the slide still go by every arrival, not by distinct rows.
        #expect(held == 3, "the list held \(held) arrivals")
        // The finger drags instead of lifting: the held rows count.
        host.controller.scrollViewWillBeginDragging(host.list)
        #expect(host.unseen == 2, "held rows 50 and 60 counted \(host.unseen)")
        host.list.tracksInTests = false
        host.settle()
    }

    /// Rows held under a resting finger count when the status bar scrolls the list to its top, and
    /// that scroll ends at the newest end, so the count is 0 again and the held rows are not counted
    /// a second time by a drag that starts later.
    @Test func rowsHeldWhenTheStatusBarScrollsCountOnce() throws {
        let host = Host()
        defer { host.window.isHidden = true }
        host.list.tracksInTests = true
        try host.post(50)
        try host.post(60)
        #expect(host.unseen == 0)
        #expect(host.controller.scrollViewShouldScrollToTop(host.list))
        #expect(host.unseen == 2, "held rows 50 and 60 counted \(host.unseen)")
        host.controller.scrollViewDidScrollToTop(host.list)
        #expect(host.unseen == 0, "back at the newest end the count is \(host.unseen)")
        host.controller.scrollViewWillBeginDragging(host.list)
        #expect(host.unseen == 0, "the held rows counted again: \(host.unseen)")
        host.list.tracksInTests = false
        host.settle()
    }

    /// The count's own rules: each row once, a reset counts afresh, and past the cap it stops
    /// remembering rows and counts every arrival (bounded memory).
    @Test func theCountIsBounded() {
        var count = PagedListArrivals<Int>()
        #expect(count.add([1, 2, 1, 2, 1]) == 2)
        #expect(count.count == 2)
        var held = PagedListArrivals<Int>()
        held.add([2, 3])
        #expect(count.add(held) == 1)
        #expect(count.count == 3)
        count.reset()
        #expect(count.isEmpty)
        #expect(count.add([1]) == 1)

        let cap = PagedListArrivals<Int>.dedupeCap
        var flood = PagedListArrivals<Int>()
        flood.add(0 ..< cap)
        #expect(flood.count == cap)
        #expect(flood.add([0, 1]) == 0, "a row counted before the cap is still known")
        #expect(flood.add([cap, cap]) == 2, "past the cap every arrival counts")
        #expect(flood.ids.count == cap, "the remembered rows stop at the cap")
        #expect(flood.count == cap + 2)
    }
}
#endif
