#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// A fling meets rows taller than their estimate above the reader (verify/paged-list.md, "A layout
/// pass mid-scroll moves nothing"). Each frame of the fling, the row being read moves by the fling's
/// own step and nothing else: the correction for a row that sized above it lands in the same frame,
/// never owed into a later one. Fleet runs showed it owed mid-fling and paid late or never
/// (`PagedListUITests/testWindowedHugeListKeepsMemoryBounded`, 54-317 pt in one frame; stress
/// `testUpFastHugeWindowed` 22-44 pt, `testDownFastHugeWindowed` 74-108 pt:
/// `trail=d-3.9,K-0.1,m+74.3 decelerating=true pending=74.3`).
///
/// These pin the rule in every frame of a simulated fling. A unit-test host sizes the rows inside the
/// pass (they pass on the base 7a8a333d too); the path the fleet hit, a cell UIKit prepared ahead of a
/// real deceleration and sized outside a pass, needs a real fling: `PagedListUITests` and
/// `PagedListStressUITests` reproduce it (red on the base).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct PagedListFlingCorrectionTests {
    struct Row: Identifiable, Equatable {
        let id: Int
    }

    /// The list's estimate is 44 pt: every row is three times that, so each one that comes into view
    /// measures 88 pt taller than the layout had it.
    static let rowHeight: CGFloat = 132

    /// Rows that grow on their own, with no change to their value (their content grew: an image that
    /// loaded, a preview that expanded): the cell sizes itself outside the list's own passes.
    @MainActor final class Grown: ObservableObject {
        @Published var heights: [Int: CGFloat] = [:]
    }

    struct RowView: View {
        let row: Row
        @ObservedObject var grown: Grown
        var body: some View {
            let height = grown.heights[row.id] ?? PagedListFlingCorrectionTests.rowHeight
            Text("Row \(row.id)").frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .leading)
        }
    }

    @MainActor final class Host {
        let window: UIWindow
        let controller: PagedListController<Row, RowView>
        let probe = PagedListProbe()
        let grown = Grown()
        var worst: CGFloat = 0
        var worstDetail = ""
        var list: PagedListCollectionView { controller.collectionView }

        init(probed: Bool, cachesHeights: Bool = true, direction: PagedListDirection = .down) {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let root = UIViewController()
            window.rootViewController = root
            let holder = UIView(frame: CGRect(x: 0, y: 200, width: 402, height: 420))
            root.view.addSubview(holder)
            let grown = grown
            controller = PagedListController(direction: direction, row: { RowView(row: $0, grown: grown) },
                                             edgeView: { _, _ in AnyView(EmptyView()) })
            controller.animatesNewest = false
            controller.cachesHeights = cachesHeights
            controller.collectionView.frame = holder.bounds
            holder.addSubview(controller.collectionView)
            window.makeKeyAndVisible()
            if probed {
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
            controller.update(items: (0 ..< 400).map { Row(id: $0) }, edge: .end)
            settle()
        }

        isolated deinit {
            window.isHidden = true
        }

        func settle() {
            for _ in 0 ..< 6 {
                list.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }

        func attributes(_ item: Int) -> UICollectionViewLayoutAttributes? {
            list.layoutAttributesForItem(at: IndexPath(item: item, section: 0))
        }

        func top(_ item: Int) -> CGFloat? {
            attributes(item).map { list.convert($0.frame.origin, to: nil).y }
        }

        var readerTop: CGFloat { list.contentOffset.y + list.adjustedContentInset.top }

        /// The first row whose top is in view: the row being read.
        func reading() -> Int? {
            list.indexPathsForVisibleItems.sorted().map(\.item).first { item in
                guard let frame = attributes(item)?.frame else { return false }
                return frame.minY >= readerTop - 0.5 && frame.maxY > readerTop + 0.5
            }
        }

        /// A finger jumps the list to row `item` (rows around it never drawn: estimated) and lets go.
        func jump(to item: Int) throws {
            list.tracksInTests = true
            for _ in 0 ..< 2 {
                let minY = try #require(attributes(item)?.frame.minY)
                list.contentOffset.y = minY - list.adjustedContentInset.top
                settle()
            }
            list.tracksInTests = false
            controller.scrollViewDidEndDragging(list, willDecelerate: false)
            settle()
        }

        /// One display frame of a fling: the deceleration's step, the layout pass, the commit, and the
        /// run loop turn in which UIKit prepares cells ahead of the scroll (sizing them outside a pass).
        /// `between` runs after the step and before the pass (before the step, `changeFirst`). Returns how far row `item` moved on
        /// screen, less the step (0: the fling's step moved it and nothing else).
        func frame(step: CGFloat, holding item: Int, changeFirst: Bool = false, between: () -> Void = {}) throws -> CGFloat {
            let before = try #require(top(item))
            if changeFirst { between() }
            list.contentOffset.y += step
            if !changeFirst { between() }
            list.layoutIfNeeded()
            CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(0.016))
            list.layoutIfNeeded()
            let after = try #require(top(item))
            return (after - before) + step
        }
    }

    /// A fling up from deep in the list, through rows never drawn, each three times its estimate: the
    /// rows that come into view above the reader measure 88 pt taller than the layout had them, and
    /// the row being read moves by the fling's own step in every frame. With and without the probe
    /// (the app's lists set none, and the probe's sample ends the ledger's interval).
    @Test(arguments: [true, false])
    func aFlingUpThroughTallRowsMovesTheReaderOnlyByItsSteps(probed: Bool) throws {
        let host = Host(probed: probed)
        try host.jump(to: 300)
        host.worst = 0
        host.worstDetail = ""
        host.list.deceleratesInTests = true
        defer { host.list.deceleratesInTests = false }
        var worstFrame: CGFloat = 0
        var worstAt = ""
        var measuredAbove = 0
        let estimated = try #require(host.attributes(250)?.frame.height)
        try #require(estimated < Self.rowHeight - 1, "row 250 has its real height before it was drawn")
        for index in 0 ..< 60 {
            // Fast at first, slowing as a deceleration does.
            let step = -max(4, 60 - CGFloat(index))
            let reading = try #require(host.reading())
            let above = (reading - 4 ..< reading).filter { (host.attributes($0)?.frame.height ?? 0) < Self.rowHeight - 1 }.count
            let moved = try host.frame(step: step, holding: reading)
            measuredAbove += above
            if abs(moved) > abs(worstFrame) {
                worstFrame = moved
                worstAt = "frame \(index) row \(reading) step \(step)"
            }
        }
        #expect(measuredAbove > 0, "no row above the reader measured on the way up")
        let outside = host.controller.sizedAboveOutsidePass
        #expect(abs(worstFrame) <= 0.5, "the row being read moved \(worstFrame) pt beyond the fling's step (\(worstAt); \(outside) rows above sized outside a pass)")
        if probed {
            #expect(abs(host.worst) <= 0.5, "the measure read a \(host.worst) pt shift: \(host.worstDetail)")
        }
    }

    /// Mid-fling, rows above the reader grow to three times their height on their own (their content
    /// grew, not their value), outside the list's own passes: the frame they land in moves the row
    /// being read by the fling's step and nothing else.
    @Test(arguments: [true, false])
    func rowsAboveTheReaderThatGrowMidFlingMoveNothing(probed: Bool) throws {
        // No height cache: the rows' values do not change, so a cached height would hold them.
        let host = Host(probed: probed, cachesHeights: false)
        try host.jump(to: 120)
        host.settle()
        host.worst = 0
        host.worstDetail = ""
        host.list.deceleratesInTests = true
        defer { host.list.deceleratesInTests = false }
        var worstFrame: CGFloat = 0
        var worstAt = ""
        for index in 0 ..< 24 {
            let step: CGFloat = index.isMultiple(of: 2) ? -6 : 6
            let reading = try #require(host.reading())
            // The row cut by the top edge, or the row above it, every frame to a new height.
            let grows = reading - 1 - (index % 2)
            let height = (index / 2).isMultiple(of: 2) ? 3 * Self.rowHeight : 2 * Self.rowHeight
            // Half the frames grow it before the fling's step, so the step runs the same way as a
            // correction still owed (a step down a `.down` list, a row above grown taller).
            let moved = try host.frame(step: step, holding: reading, changeFirst: index % 4 >= 2) {
                host.grown.heights[grows] = height
            }
            if abs(moved) > abs(worstFrame) {
                worstFrame = moved
                worstAt = "frame \(index) row \(reading) grew \(grows)"
            }
        }
        let landed = host.grown.heights.filter { id, height in abs((host.attributes(id)?.frame.height ?? 0) - height) < 0.5 }.count
        #expect(landed > 0, "no row that grew took its new height: the growth did not land")
        #expect(abs(worstFrame) <= 0.5, "the row being read moved \(worstFrame) pt beyond the fling's step (\(worstAt))")
        if probed {
            #expect(abs(host.worst) <= 0.5, "the measure read a \(host.worst) pt shift: \(host.worstDetail)")
        }
    }

    /// A fling's step carries the row being read past the top edge, and that row grows in the same
    /// frame: it is above the reader now, so the rows below it stay put (the layout's own correction),
    /// and the row under it moves by the step alone. Holding the row the last frame read undid that
    /// correction and moved every row below by the growth.
    @Test(arguments: [true, false])
    func aRowAFlingCarriesPastTheTopEdgeThatGrowsMovesNothingBelowIt(probed: Bool) throws {
        let host = Host(probed: probed, cachesHeights: false)
        try host.jump(to: 120)
        host.list.deceleratesInTests = true
        defer { host.list.deceleratesInTests = false }
        // Row 120's top 4 pt below the top edge, as the last frame left it.
        let minY = try #require(host.attributes(120)?.frame.minY)
        host.list.contentOffset.y = minY - 4 - host.list.adjustedContentInset.top
        host.settle()
        let moved = try host.frame(step: 10, holding: 121) {
            host.grown.heights[120] = 2 * Self.rowHeight
        }
        let grown = try #require(host.attributes(120)?.frame.height)
        #expect(abs(grown - 2 * Self.rowHeight) < 0.5, "row 120 measured \(grown) pt: the growth did not land")
        #expect(abs(moved) <= 0.5, "the row under the grown row moved \(moved) pt beyond the fling's step")
    }

    /// An `.up` list (a chat) at its newest row: a drag leaves the newest end, and the newest row grows
    /// in the same frame (a streaming reply). A row below the reader grows downward: the rows the reader
    /// sees move by the drag alone.
    @Test func anUpListLeavingItsNewestEndWhileTheNewestRowGrowsMovesTheReaderByTheDragAlone() throws {
        let host = Host(probed: true, cachesHeights: false, direction: .up)
        host.list.tracksInTests = true
        defer { host.list.tracksInTests = false }
        let newest = 399
        let reading = try #require(host.reading())
        try #require(reading < newest, "the reader is on the newest row itself")
        let moved = try host.frame(step: -20, holding: reading) {
            host.grown.heights[newest] = 2 * Self.rowHeight
        }
        #expect(abs(moved) <= 0.5, "the row being read moved \(moved) pt beyond the drag")
        let next = try host.frame(step: -20, holding: reading)
        #expect(abs(next) <= 0.5, "the row being read moved \(next) pt beyond the next drag step")
    }

    /// A drag from rest: its first step moves the row being read by the step alone, and so does every
    /// step after it (the first pass starts from the cells as drawn, against the offset they were drawn
    /// at, not the one the step left).
    @Test(arguments: [true, false])
    func aDragFromRestMovesTheReaderByItsStepsAlone(probed: Bool) throws {
        let host = Host(probed: probed)
        try host.jump(to: 120)
        host.settle()
        host.list.tracksInTests = true
        defer { host.list.tracksInTests = false }
        for index in 0 ..< 4 {
            let reading = try #require(host.reading())
            let moved = try host.frame(step: 12, holding: reading)
            #expect(abs(moved) <= 0.5, "step \(index) of the drag moved the row being read \(moved) pt beyond the step")
        }
    }
}
#endif
