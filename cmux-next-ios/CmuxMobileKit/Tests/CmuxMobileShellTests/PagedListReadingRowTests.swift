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
        /// Intervals the measure judged since `measure()` (an update's own is one).
        var samples = 0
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
                guard let self else { return }
                self.samples += 1
                if abs(shift) > abs(self.worst) { self.worst = shift }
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
            samples = 0
        }

        /// A fling's last step: the finger is down with row `item`'s top `inView` points below the top
        /// edge, as the last layout pass drew it; the next step carries the list `step` points on, and the
        /// scroll ends there before any layout pass (UIKit ends a deceleration on the step that stops it).
        func endScroll(at item: Int, inView: CGFloat, step: CGFloat) throws {
            list.tracksInTests = true
            for _ in 0 ..< 2 {
                let minY = try #require(list.layoutAttributesForItem(at: IndexPath(item: item, section: 0))?.frame.minY)
                list.contentOffset.y = minY - inView - list.adjustedContentInset.top
                settle()
            }
            list.contentOffset.y += step
            list.tracksInTests = false
            controller.scrollViewDidEndDragging(list, willDecelerate: false)
        }

        /// One layout pass, as the next display frame runs it: the list's own pass, exactly once.
        /// `setNeedsLayout()` then `layoutIfNeeded()` can run more than one, and a second pass
        /// refreshes the row the next update reads, which closes the window a test needs open.
        func onePass() throws {
            let before = list.passesInTests
            list.layoutSubviews()
            let ran = list.passesInTests - before
            try #require(ran == 1, "\(ran) layout passes ran, not one")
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
        // The update's own interval is measured: a row landing right under the row being read once
        // made the measure skip it (review of #71347, M1), so it could not see this restore regress.
        #expect(host.samples == 1, "the measure judged \(host.samples) intervals in the update, not its own")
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

    /// A scroll ends on the step that carried the row the last pass read (row 10) 6 pt past the top
    /// edge, and an edit grows that row before any layout pass: the rows below it stay put. The place
    /// taken at the scroll's end kept the last pass's reading row, so the update kept row 10's top and
    /// moved the row being read (row 11) down by the growth (review of #71347, M4).
    @Test func aCutRowThatGrowsRightAfterAScrollEndsMovesNothingBelowIt() throws {
        let host = Host()
        try host.endScroll(at: 10, inView: 6, step: 12)
        let below = try #require(host.top(11))
        host.rows[10].height = 82
        host.update()
        host.settle()
        let grown = try #require(host.height(10))
        #expect(abs(grown - 82) < 0.5, "row 10 measured \(grown) pt: the growth did not land")
        let after = try #require(host.top(11))
        #expect(abs(after - below) <= 0.5, "the row being read moved \(after - below) pt when the cut row grew")
    }

    /// The same, with exactly one layout pass between the scroll's end and the edit: the pass reads
    /// row 11, so the update's anchor keeps it, but the place the pass kept was taken before it read
    /// row 11 and still reads row 10, and its restore after the update's put row 10's top back and
    /// moved row 11 down by the growth. One update keeps one row (stress run 46594251393: a landing
    /// moved the reader 203 pt; review of #71347, H0). A second pass before the edit refreshes the
    /// place, so this needs exactly one.
    @Test func anUpdateOnePassAfterAScrollEndsKeepsOneRow() throws {
        let host = Host()
        try host.endScroll(at: 10, inView: 6, step: 12)
        try host.onePass()
        let below = try #require(host.top(11))
        host.rows[10].height = 82
        host.update()
        host.settle()
        let after = try #require(host.top(11))
        #expect(abs(after - below) <= 0.5, "the row being read moved \(after - below) pt: the update kept two rows")
    }

    /// Mid-fling, two updates land before the next layout pass: an edit far away, then a row inserted
    /// right under the row being read (row 10, carried 6 pt past the top edge). Both keep row 10 where
    /// the scroll put it, and the measure follows the row they keep: after the first update it followed
    /// the first readable row (row 11), and read the second update's insert as a 60 pt shift of a row
    /// no restore kept (review of #71347, M4).
    @Test func twoUpdatesBeforeAPassAreMeasuredByTheRowTheyKeep() throws {
        let host = Host()
        try host.rest(at: 10, cut: -6)
        host.list.tracksInTests = true
        defer { host.list.tracksInTests = false }
        host.list.contentOffset.y += 12
        let scrolled = try #require(host.top(10))
        host.measure()
        host.rows[150].height = 90
        host.update()
        host.rows.insert(Row(id: 1000), at: 11)
        host.update()
        #expect(host.samples == 2, "the measure judged \(host.samples) of the two updates")
        let after = try #require(host.top(10))
        #expect(abs(after - scrolled) <= 0.5, "the row being read moved \(after - scrolled) pt under the insert")
        #expect(abs(host.worst) <= 0.5, "the measure read a \(host.worst) pt shift: \(host.worstDetail)")
    }

    /// The probe's reading row (the lab's Remove, Move and Grow act on it) is the row an update keeps
    /// still first: the first whose top is in view, not the row cut by the top edge above it (review of
    /// #71347, L5).
    @Test func theReadingRowIsTheRowTheRestoreKeepsFirst() throws {
        let host = Host()
        // The place is taken where a scroll ends: row 10 cut 20 pt by the top edge, then right at it.
        try host.endScroll(at: 10, inView: -20, step: 0)
        #expect(host.probe.readingID == AnyHashable(11), "the probe reads row \(String(describing: host.probe.readingID))")
        try host.endScroll(at: 10, inView: 0, step: 0)
        #expect(host.probe.readingID == AnyHashable(10), "the probe reads row \(String(describing: host.probe.readingID))")
    }

    /// Scratch only: how many passes `setNeedsLayout()` then `layoutIfNeeded()` run where the H0 test
    /// needs one (red names the count).
    @Test func scratchLayoutIfNeededRunsOnePass() throws {
        let host = Host()
        try host.endScroll(at: 10, inView: 6, step: 12)
        let before = host.list.passesInTests
        host.list.setNeedsLayout()
        host.list.layoutIfNeeded()
        let ran = host.list.passesInTests - before
        #expect(ran == 1, "setNeedsLayout then layoutIfNeeded ran \(ran) layout passes")
    }
}
#endif
