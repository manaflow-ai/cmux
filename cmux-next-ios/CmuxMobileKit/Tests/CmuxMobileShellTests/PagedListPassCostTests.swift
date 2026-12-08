#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// What a layout pass reads while nothing is pending (I8-9): a scroll's passes read the row being read
/// only when a row crosses the reader's top edge or a row's frame changes, and a pass at rest with
/// nothing moved reads nothing and takes no new place. The Feed on PagedList spent about 7 ms/s of main
/// thread in that reading (keepReader, takePlace, takePassReading) while it scrolled with no update
/// pending. The other side is pinned too: the row read stays the one a full reading finds, and the
/// reader stays put when a row above it sizes itself mid-scroll, when an update lands mid-scroll, and
/// at rest.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct PagedListPassCostTests {
    struct Row: Identifiable, Equatable {
        let id: Int
        var height: CGFloat = 60
    }

    /// A row's height the row view reads on its own, with no change to its value: a cell that sizes
    /// itself in a layout pass, as a row whose content grows does.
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
        let grown = Grown()
        var rows = (0 ..< 200).map { Row(id: $0) }
        /// The largest frame shift the measure reported (with a probe).
        var worst: CGFloat = 0
        var worstDetail = ""
        var list: PagedListCollectionView { controller.collectionView }

        init(cachesHeights: Bool = true, measures: Bool = false) {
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
            if measures {
                let probe = PagedListProbe()
                probe.frameShift = { [weak self] shift in
                    guard let self, abs(shift) > abs(self.worst) else { return }
                    self.worst = shift
                }
                probe.shiftDetail = { [weak self] shift, detail in
                    guard let self, abs(shift) >= abs(self.worst) else { return }
                    self.worstDetail = detail
                }
                controller.probe = probe
            }
            controller.update(items: rows, edge: .end)
            settle()
        }

        /// Lays the list out and commits the frame, turning the run loop between passes.
        func settle() {
            for _ in 0 ..< 6 {
                list.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }

        /// One layout pass, as the next display frame runs it.
        func onePass() {
            list.setNeedsLayout()
            list.layoutIfNeeded()
        }

        /// One step of a scroll by `dy` points and the pass that draws it.
        func step(_ dy: CGFloat) {
            list.contentOffset.y += dy
            onePass()
        }

        func update() {
            controller.update(items: rows, edge: .end)
        }

        func index(of id: Int) -> Int? {
            rows.firstIndex { $0.id == id }
        }

        /// The window y of the top of the row with id `id`.
        func top(_ id: Int) -> CGFloat? {
            guard let item = index(of: id),
                  let attributes = list.layoutAttributesForItem(at: IndexPath(item: item, section: 0)) else { return nil }
            return list.convert(attributes.frame.origin, to: nil).y
        }

        func height(_ id: Int) -> CGFloat? {
            guard let item = index(of: id) else { return nil }
            return list.layoutAttributesForItem(at: IndexPath(item: item, section: 0))?.frame.height
        }

        /// The window y of the list's visible top edge.
        var topEdge: CGFloat {
            list.convert(CGPoint(x: 0, y: list.bounds.minY + list.adjustedContentInset.top), to: nil).y
        }

        /// The row being read, read in full from the layout as the list defines it: the first row whose
        /// top is in view, the row cut by the top edge only when no row's top is.
        func readingNow() -> PagedListCellID<Int>? {
            let top = list.contentOffset.y + list.adjustedContentInset.top
            var cut: Int?
            for path in list.indexPathsForVisibleItems.sorted() {
                guard path.item < rows.count, let frame = list.layoutAttributesForItem(at: path)?.frame,
                      frame.maxY > top + 0.5 else { continue }
                if frame.minY < top - 0.5 {
                    if cut == nil { cut = rows[path.item].id }
                    continue
                }
                return .row(rows[path.item].id)
            }
            return cut.map { .row($0) }
        }

        /// Scrolls as a finger does until the row with id `id` has its top `cut` points above the top
        /// edge, its rows measuring on the way, and lets go: the list at rest there.
        func rest(at id: Int, cut: CGFloat) throws {
            let item = try #require(index(of: id))
            list.tracksInTests = true
            for _ in 0 ..< 2 {
                let minY = try #require(list.layoutAttributesForItem(at: IndexPath(item: item, section: 0))?.frame.minY)
                list.contentOffset.y = minY + cut - list.adjustedContentInset.top
                settle()
            }
            list.tracksInTests = false
            settle()
            // The pass that takes the place at rest.
            onePass()
            let rowTop = try #require(top(id))
            let now = topEdge - rowTop
            try #require(abs(now - cut) < 0.5, "row \(id) is \(now) pt past the top edge, not \(cut)")
        }
    }

    /// A finger scrolls 60 pt in 2 pt steps over rows already measured, with nothing pending: one pass a
    /// step, and the row being read is read again only when a row crosses the top edge (base: every
    /// pass). Every pass still reads the row a full reading finds.
    @Test func aScrollWithNothingPendingReadsOncePerRowCrossingTheTopEdge() throws {
        let host = Host()
        // Measure the rows the scroll passes over, then come back.
        try host.rest(at: 16, cut: 0)
        try host.rest(at: 10, cut: 20)
        host.list.tracksInTests = true
        defer { host.list.tracksInTests = false }
        host.onePass()
        let readings = host.controller.passReadings
        var last = host.controller.passReading
        var crossings = 0
        var mismatches = 0
        for _ in 0 ..< 30 {
            host.step(2)
            let reading = host.controller.passReading
            if reading != host.readingNow() { mismatches += 1 }
            if reading != last {
                crossings += 1
                last = reading
            }
        }
        let read = host.controller.passReadings - readings
        #expect(mismatches == 0, "\(mismatches) of 30 passes kept a row a full reading does not find")
        #expect(crossings >= 1, "the scroll crossed no row: the case does not cover a crossing")
        #expect(read <= crossings + 1, "30 passes read the row being read \(read) times for \(crossings) crossings")
    }

    /// An update replaces the row being read with a new row of the same height, at rest and then
    /// mid-drag: every frame stays where it was, so only the update's own change count makes the next
    /// pass read again. The pass then reads the new row, and it stays where the old one was.
    @Test func anUpdateThatReplacesTheRowBeingReadAtTheSameHeightIsReadAgain() throws {
        let host = Host(measures: true)
        try host.rest(at: 16, cut: 0)
        try host.rest(at: 10, cut: 20)
        for _ in 0 ..< 3 { host.onePass() }
        #expect(host.controller.passReading == .row(11), "the row being read is \(String(describing: host.controller.passReading)), not 11")
        let place = try #require(host.top(11))
        let at = try #require(host.index(of: 11))
        host.rows[at] = Row(id: 2000)
        host.update()
        host.settle()
        host.onePass()
        #expect(host.controller.passReading == .row(2000), "at rest the pass kept \(String(describing: host.controller.passReading)), not the new row 2000")
        let atRest = try #require(host.top(2000))
        #expect(abs(atRest - place) <= 0.5, "the new row is \(atRest - place) pt from where row 11 was")

        host.list.tracksInTests = true
        defer { host.list.tracksInTests = false }
        for _ in 0 ..< 3 { host.step(2) }
        let current = try #require(host.controller.passReading)
        guard case .row(let currentID) = current else {
            Issue.record("the row being read is not a row: \(current)")
            return
        }
        let before = try #require(host.top(currentID))
        let index = try #require(host.index(of: currentID))
        host.rows[index] = Row(id: 3000)
        host.update()
        host.onePass()
        #expect(host.controller.passReading == .row(3000), "mid-drag the pass kept \(String(describing: host.controller.passReading)), not the new row 3000")
        #expect(host.controller.passReading == host.readingNow(), "the pass kept a row a full reading does not find")
        let midDrag = try #require(host.top(3000))
        #expect(abs(midDrag - before) <= 0.5, "the new row is \(midDrag - before) pt from where row \(currentID) was")
        #expect(abs(host.worst) <= 0.5, "the measure read a \(host.worst) pt shift: \(host.worstDetail)")
    }

    /// At rest, passes with nothing moved read nothing and take no new place. A row cut by the top edge
    /// then sizes itself (its content grew, its value the same): the rows below stay put, the row being
    /// read is read again once, and the passes after read nothing again.
    @Test func atRestPassesReadNothingAndARowThatGrowsAboveTheReaderMovesNothing() throws {
        // No height cache: the row's value does not change, so a cached height would hold it at 60.
        let host = Host(cachesHeights: false, measures: true)
        try host.rest(at: 10, cut: 20)
        let readings = host.controller.passReadings
        let captures = host.controller.placeCaptures
        for _ in 0 ..< 10 { host.onePass() }
        let idleReads = host.controller.passReadings - readings
        let idleCaptures = host.controller.placeCaptures - captures
        #expect(idleReads == 0, "10 passes at rest read the row being read \(idleReads) times")
        #expect(idleCaptures == 0, "10 passes at rest captured the place \(idleCaptures) times")

        let below = try #require(host.top(11))
        host.worst = 0
        let beforeGrowth = host.controller.passReadings
        host.grown.heights[10] = 82
        host.settle()
        let growthReads = host.controller.passReadings - beforeGrowth
        #expect(growthReads >= 1, "the passes that sized row 10 never read the row being read again")
        let grown = try #require(host.height(10))
        #expect(abs(grown - 82) < 0.5, "row 10 measured \(grown) pt: the growth did not land")
        let after = try #require(host.top(11))
        #expect(abs(after - below) <= 0.5, "the row under the cut row moved \(after - below) pt at rest")
        #expect(host.controller.passReading == host.readingNow(), "the pass kept a row a full reading does not find")
        #expect(abs(host.worst) <= 0.5, "the measure read a \(host.worst) pt shift: \(host.worstDetail)")

        host.onePass()
        let settledReads = host.controller.passReadings
        let settledCaptures = host.controller.placeCaptures
        for _ in 0 ..< 10 { host.onePass() }
        let laterReads = host.controller.passReadings - settledReads
        let laterCaptures = host.controller.placeCaptures - settledCaptures
        #expect(laterReads == 0, "10 passes at rest after the growth read the row \(laterReads) times")
        #expect(laterCaptures == 0, "10 passes at rest after the growth captured the place \(laterCaptures) times")
        let still = try #require(host.top(11))
        #expect(abs(still - below) <= 0.5, "the row being read moved \(still - below) pt over the passes at rest")
    }

    /// Mid-drag, after passes that read nothing, the row cut by the top edge sizes itself: the rows below
    /// stay put, and the scroll's next steps move the row being read by exactly each step, read again
    /// from the layout's new frames.
    @Test func aRowAboveTheReaderThatSizesItselfMidScrollKeepsTheReader() throws {
        let host = Host(cachesHeights: false, measures: true)
        try host.rest(at: 16, cut: 0)
        try host.rest(at: 10, cut: 20)
        host.list.tracksInTests = true
        defer { host.list.tracksInTests = false }
        for _ in 0 ..< 5 { host.step(2) }
        host.worst = 0
        let below = try #require(host.top(11))
        host.grown.heights[10] = 82
        host.settle()
        let grown = try #require(host.height(10))
        #expect(abs(grown - 82) < 0.5, "row 10 measured \(grown) pt: the growth did not land")
        let after = try #require(host.top(11))
        #expect(abs(after - below) <= 0.5, "the row under the cut row moved \(after - below) pt mid-drag")
        #expect(host.controller.passReading == host.readingNow(), "the pass kept a row a full reading does not find")

        var mismatches = 0
        var worstStep: CGFloat = 0
        for _ in 0 ..< 20 {
            let before = try #require(host.top(13))
            host.step(3)
            let now = try #require(host.top(13))
            let off = abs((now - before) + 3)
            if off > abs(worstStep) { worstStep = off }
            if host.controller.passReading != host.readingNow() { mismatches += 1 }
        }
        #expect(worstStep <= 0.5, "a 3 pt step moved row 13 \(worstStep) pt more or less than the step")
        #expect(mismatches == 0, "\(mismatches) of 20 passes kept a row a full reading does not find")
        #expect(abs(host.worst) <= 0.5, "the measure read a \(host.worst) pt shift: \(host.worstDetail)")
    }

    /// Mid-drag, after passes that read nothing, an update inserts rows above the reader and grows a row
    /// on screen: the row being read stays where the scroll put it, it is read again from the new rows,
    /// and the scroll's next steps read only at a crossing again.
    @Test func anUpdateMidScrollKeepsTheReaderAndReadsAgain() throws {
        let host = Host(measures: true)
        try host.rest(at: 16, cut: 0)
        try host.rest(at: 10, cut: 20)
        host.list.tracksInTests = true
        defer { host.list.tracksInTests = false }
        for _ in 0 ..< 5 { host.step(2) }
        host.worst = 0
        let reading = try #require(host.top(11))
        host.rows.insert(contentsOf: [Row(id: 1000, height: 70), Row(id: 1001, height: 50)], at: 3)
        let grownAt = try #require(host.index(of: 14))
        host.rows[grownAt].height = 90
        host.update()
        host.settle()
        let after = try #require(host.top(11))
        #expect(abs(after - reading) <= 0.5, "the row being read moved \(after - reading) pt under the update")
        #expect(host.controller.passReading == host.readingNow(), "the pass after the update kept a row a full reading does not find")
        let grown = try #require(host.height(14))
        #expect(abs(grown - 90) < 0.5, "row 14 measured \(grown) pt: the edit did not land")

        let readings = host.controller.passReadings
        var last = host.controller.passReading
        var crossings = 0
        var mismatches = 0
        for _ in 0 ..< 30 {
            host.step(2)
            let now = host.controller.passReading
            if now != host.readingNow() { mismatches += 1 }
            if now != last {
                crossings += 1
                last = now
            }
        }
        let read = host.controller.passReadings - readings
        #expect(mismatches == 0, "\(mismatches) of 30 passes after the update kept a row a full reading does not find")
        #expect(read <= crossings + 2, "30 passes after the update read the row \(read) times for \(crossings) crossings")
        #expect(abs(host.worst) <= 0.5, "the measure read a \(host.worst) pt shift: \(host.worstDetail)")
    }
}
#endif
