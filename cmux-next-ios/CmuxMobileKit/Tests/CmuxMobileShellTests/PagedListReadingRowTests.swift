#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// The row being read, on the controller itself: one row for the restore, the frame-shift measure and
/// the per-pass hold. The stress gate went red on all 22 cases (run 46535783801, 19-148 pt) when the
/// restore kept the row under a row cut by the top edge (b4e54c7b) while the measure still followed
/// the cut row, and when a row inserted under the row being read, as a fling carried it past the top
/// edge, kept the row below the insert instead (`@a1,U-83.0,r'+132.7`).
@MainActor
@Suite(.serialized) struct PagedListReadingRowTests {
    struct Row: Identifiable, Equatable {
        let id: Int
        var height: CGFloat = 60
    }

    /// A row's height the row view reads on its own, with no change to its value: a cell that sizes
    /// itself in a layout pass (its SwiftUI content changed), as a row whose content grows does.
    @MainActor final class Grown: ObservableObject {
        @Published var heights: [Int: CGFloat] = [:]
    }

    struct RowView: View {
        let row: Row
        @ObservedObject var grown: Grown
        var body: some View {
            let height = grown.heights[row.id] ?? row.height
            Text("Row \(row.id)").frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .leading)
        }
    }

    @MainActor final class Host {
        let window: UIWindow
        let controller: PagedListController<Row, RowView>
        let probe = PagedListProbe()
        let grown = Grown()
        var rows = (0 ..< 200).map { Row(id: $0) }
        /// The largest frame shift the measure reported since `measure()`, with its detail.
        var worst: CGFloat = 0
        var worstDetail = ""
        var list: PagedListCollectionView { controller.collectionView }

        init(cachesHeights: Bool = true) {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let root = UIViewController()
            window.rootViewController = root
            let holder = UIView(frame: CGRect(x: 0, y: 200, width: 402, height: 420))
            root.view.addSubview(holder)
            let grown = grown
            controller = PagedListController(direction: .down, row: { RowView(row: $0, grown: grown) },
                                             edgeView: { _, _ in AnyView(EmptyView()) })
            controller.animatesNewest = false
            controller.cachesHeights = cachesHeights
            controller.collectionView.frame = holder.bounds
            holder.addSubview(controller.collectionView)
            window.makeKeyAndVisible()
            probe.frameShift = { [weak self] shift in
                guard let self, abs(shift) > abs(self.worst) else { return }
                self.worst = shift
            }
            probe.shiftDetail = { [weak self] shift, detail in
                guard let self, abs(shift) >= abs(self.worst) else { return }
                self.worstDetail = detail
            }
            controller.probe = probe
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

        /// Starts a new measure: only shifts after this count.
        func measure() {
            worst = 0
            worstDetail = ""
        }

        func update() {
            controller.update(items: rows, edge: .end)
        }

        func top(_ item: Int) -> CGFloat? {
            guard let attributes = list.layoutAttributesForItem(at: IndexPath(item: item, section: 0)) else { return nil }
            return list.convert(attributes.frame.origin, to: nil).y
        }

        func height(_ item: Int) -> CGFloat? {
            list.layoutAttributesForItem(at: IndexPath(item: item, section: 0))?.frame.height
        }

        /// The window y of the list's visible top edge.
        var topEdge: CGFloat {
            list.convert(CGPoint(x: 0, y: list.bounds.minY + list.adjustedContentInset.top), to: nil).y
        }

        /// Scrolls as a finger does until row `item`'s top is `cut` points above the top edge (below it
        /// when negative), its rows measuring on the way, and lets go: the list at rest there.
        func rest(at item: Int, cut: CGFloat) throws {
            list.tracksInTests = true
            for _ in 0 ..< 2 {
                let minY = try #require(list.layoutAttributesForItem(at: IndexPath(item: item, section: 0))?.frame.minY)
                list.contentOffset.y = minY + cut - list.adjustedContentInset.top
                settle()
            }
            list.tracksInTests = false
            settle()
            let now = topEdge - (try #require(top(item)))
            try #require(abs(now - cut) < 0.5, "row \(item) is \(now) pt past the top edge, not \(cut)")
        }
    }

    /// The row cut by the top edge grows at rest (the stress lab's edits): the rows below it stay put
    /// and the measure follows the row being read, the first whose top is in view, so it reads no
    /// shift. Following the cut row, it read the cut row's own growth as a shift (stress run
    /// 46535783801, the edits cases: 27-58 pt, the lab's edit making a row a line or two longer).
    @Test func aCutRowThatGrowsMovesNothingAndMeasuresNoShift() throws {
        let host = Host()
        try host.rest(at: 10, cut: 20)
        let below = try #require(host.top(11))
        host.measure()
        host.rows[10].height = 82
        host.update()
        host.settle()
        let grown = try #require(host.height(10))
        #expect(abs(grown - 82) < 0.5, "row 10 measured \(grown) pt: the growth did not land")
        let after = try #require(host.top(11))
        #expect(abs(after - below) <= 0.5, "the row under the cut row moved \(after - below) pt")
        #expect(abs(host.worst) <= 0.5, "the measure read a \(host.worst) pt shift: \(host.worstDetail)")
    }

    /// A fling carries the row being read a few points past the top edge, and before the next layout
    /// pass a row is inserted right under it (the stress lab's inserts): the row being read stays
    /// where the scroll put it. Passing it over as the cut row kept the row under the insert still and
    /// moved the row being read up by the inserted row's height (stress run 46535783801:
    /// `@a1,U-83.0,r'+132.7`, 106 pt in down-fast-inserts).
    @Test func aRowInsertedUnderTheRowBeingReadAsAFlingCarriesItPastTheTopEdgeLeavesItWhereTheScrollPutIt() throws {
        let host = Host()
        try host.rest(at: 10, cut: -6)
        host.measure()
        // The fling's step: row 10 now 6 pt past the top edge, with no layout pass since.
        host.list.tracksInTests = true
        defer { host.list.tracksInTests = false }
        host.list.contentOffset.y += 12
        let scrolled = try #require(host.top(10))
        host.rows.insert(Row(id: 1000), at: 11)
        host.update()
        host.settle()
        let inserted = try #require(host.height(11))
        #expect(abs(inserted - 60) < 0.5, "the inserted row measured \(inserted) pt")
        let after = try #require(host.top(10))
        #expect(abs(after - scrolled) <= 0.5, "the row being read moved \(after - scrolled) pt under the insert")
        #expect(abs(host.worst) <= 0.5, "the measure read a \(host.worst) pt shift: \(host.worstDetail)")
    }

    /// Mid-drag, the row cut by the top edge sizes itself in a layout pass (its content grew, its value
    /// the same): the rows below it stay put. The layout moves the offset by the growth for a row that
    /// starts above the top edge; the per-pass hold that kept the cut row's top put the offset back and
    /// moved every row below by the growth (review r3 of #45778, finding M2).
    @Test func aCutRowThatSizesItselfMidDragMovesNothingBelowIt() throws {
        // No height cache: the row's value does not change, so a cached height would hold it at 60.
        let host = Host(cachesHeights: false)
        try host.rest(at: 10, cut: 20)
        host.list.tracksInTests = true
        defer { host.list.tracksInTests = false }
        host.settle()
        let below = try #require(host.top(11))
        host.measure()
        host.grown.heights[10] = 82
        host.settle()
        let grown = try #require(host.height(10))
        #expect(abs(grown - 82) < 0.5, "row 10 measured \(grown) pt: the growth did not land")
        let after = try #require(host.top(11))
        #expect(abs(after - below) <= 0.5, "the row under the cut row moved \(after - below) pt mid-drag")
        #expect(abs(host.worst) <= 0.5, "the measure read a \(host.worst) pt shift: \(host.worstDetail)")
    }
}
#endif
