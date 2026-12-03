#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// I9-4: what a windowed list's window move costs inside its update. Home measured 18 ms for its
/// header and up to 17 ms for the rows the move brought, inside the update's layout pass. A header
/// that says what it draws (``PagedList/pagedHeader(id:_:)``) is measured once across window
/// moves; rows sized ahead of the move (``PagedListController/premeasure(_:done:)``) are measured
/// by no update.
@MainActor
@Suite(.serialized) struct PagedListWindowSizingTests {
    struct Row: Identifiable, Equatable, Sendable, Codable {
        let id: Int
        /// Text that wraps to a height of its own (one to several lines) instead of a fixed height.
        var long = false
        /// 60, 80 or 100 pt: far from the layout's estimate, so a row it lays out unmeasured would move.
        var height: CGFloat { 60 + CGFloat(id % 3) * 20 }
    }

    struct RowView: View {
        let row: Row
        var body: some View {
            if row.long {
                Text("Row \(row.id) " + String(repeating: "wraps onto more lines ", count: row.id % 5))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            } else {
                Text("Row \(row.id)").frame(maxWidth: .infinity, minHeight: row.height, maxHeight: row.height, alignment: .leading)
            }
        }
    }

    /// 1000 rows on the phone, the first page on hand.
    @MainActor final class Rows: PagedListSource {
        static let page = PagedListPage(items: (0 ..< 1000).map { Row(id: $0) }, nextCursor: nil)
        func firstPageNow() -> PagedListPage<Row>? { Self.page }
        func page(after cursor: String?) async throws -> PagedListPage<Row> { Self.page }
    }

    @MainActor final class Host {
        let window: UIWindow
        let controller: PagedListController<Row, RowView>
        var list: UICollectionView { controller.collectionView }

        let long: Bool

        init(rows: Range<Int>, header: Bool = false, headerID: AnyHashable? = nil, long: Bool = false,
             textSize: UIContentSizeCategory? = nil) {
            self.long = long
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            if let textSize { window.traitOverrides.preferredContentSizeCategory = textSize }
            let root = UIViewController()
            window.rootViewController = root
            let holder = UIView(frame: CGRect(x: 0, y: 200, width: 402, height: 420))
            root.view.addSubview(holder)
            controller = PagedListController(direction: .down, row: { RowView(row: $0) }, edgeView: { _, _ in AnyView(EmptyView()) })
            controller.animatesNewest = false
            if header {
                // 120 pt at the window's 402 pt, shorter when narrower: its height is the width's.
                controller.listHeader = { AnyView(Color.blue.aspectRatio(402.0 / 120.0, contentMode: .fit)) }
                controller.listHeaderID = headerID
            }
            controller.collectionView.frame = holder.bounds
            holder.addSubview(controller.collectionView)
            window.makeKeyAndVisible()
            show(rows)
        }

        /// The list's update for the rows `rows`, as ``PagedListConfig/apply(to:)`` makes it.
        func show(_ rows: Range<Int>) {
            controller.redrawChrome()
            controller.update(items: rows.map { Row(id: $0, long: long) }, edge: .end)
            settle()
        }

        func settle() {
            for _ in 0 ..< 6 {
                list.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }

        func scroll(toTopOf id: Int) {
            list.layoutIfNeeded()
            guard let indexPath = controller.indexPathForTest(.row(id)),
                  let y = list.layoutAttributesForItem(at: indexPath)?.frame.minY else { return }
            list.setContentOffset(CGPoint(x: 0, y: y - list.adjustedContentInset.top), animated: false)
            settle()
        }

        /// Scrolls so only the last `showing` points of row `id` are on screen, the rows after it below.
        func scroll(toBottomOf id: Int, showing: CGFloat) {
            list.layoutIfNeeded()
            guard let indexPath = controller.indexPathForTest(.row(id)),
                  let y = list.layoutAttributesForItem(at: indexPath)?.frame.maxY else { return }
            list.setContentOffset(CGPoint(x: 0, y: y - showing - list.adjustedContentInset.top), animated: false)
            settle()
        }

        /// The rows of `ids` with a cell on screen.
        func onScreen(_ ids: Range<Int>) -> [Int] {
            ids.filter { id in controller.indexPathForTest(.row(id)).map { list.cellForItem(at: $0) != nil } ?? false }
        }

        func height(of id: Int) -> CGFloat {
            guard let indexPath = controller.indexPathForTest(.row(id)) else { return -1 }
            return list.layoutAttributesForItem(at: indexPath)?.frame.height ?? -1
        }

        /// Sizes `rows` ahead, as a windowed model asks before a move, and waits for it to finish.
        /// Whether they were sized (nil: no answer).
        func premeasure(_ rows: Range<Int>) -> Bool? {
            var sized: Bool?
            controller.premeasure(rows.map { Row(id: $0, long: long) }) { sized = $0 }
            let deadline = Date().addingTimeInterval(5)
            while sized == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            return sized
        }

        func close() { window.isHidden = true }
    }

    /// Ten window moves under a header that says what it draws: measured once, at the first layout.
    @Test func aHeaderWithTheSameInputIsMeasuredOnceAcrossWindowMoves() throws {
        let host = Host(rows: 0 ..< 150, header: true, headerID: "tiles-1")
        defer { host.close() }
        let first = host.controller.chromeMeasures
        try #require(first >= 1, "the header was never measured")
        for move in 1 ... 10 {
            host.show(move * 5 ..< 150 + move * 5)
        }
        #expect(host.controller.chromeMeasures == first, "the header measured \(host.controller.chromeMeasures - first) times more over 10 window moves")
        // Scrolled away (its cell reused) and back: drawn again from its kept height, not measured.
        host.scroll(toTopOf: 120)
        host.scroll(toTopOf: 60)
        host.list.setContentOffset(CGPoint(x: 0, y: -host.list.adjustedContentInset.top), animated: false)
        host.settle()
        #expect(host.controller.chromeMeasures == first, "the header measured again on its way back into view")
        // What it draws changed: drawn and measured again.
        host.controller.listHeaderID = "tiles-2"
        host.show(50 ..< 200)
        let redrawn = host.controller.chromeMeasures
        #expect(redrawn > first, "a header whose input changed was not measured again")
        // Another width: its kept height is for the old one, so it is measured again.
        host.list.frame.size.width = 360
        host.settle()
        host.show(55 ..< 205)
        #expect(host.controller.chromeMeasures > redrawn, "a header at a new width was not measured again")
        // Away, back to the first width, and back to the header: drawn again, its first fit takes the
        // height kept for this width (120 pt), not the one measured last (at 360 pt).
        host.scroll(toTopOf: 120)
        host.list.frame.size.width = 402
        host.settle()
        host.list.setContentOffset(CGPoint(x: 0, y: -host.list.adjustedContentInset.top), animated: false)
        host.settle()
        let header = host.controller.indexPathForTest(.listHeader).flatMap { host.list.layoutAttributesForItem(at: $0)?.frame.height } ?? -1
        #expect(abs(header - 120) < 0.5, "the header at 402 pt lays out at \(header) pt")
    }

    /// The same moves under a header that doesn't say what it draws: drawn again on each update,
    /// as before (the screen's view may have changed), so it is measured again.
    @Test func aHeaderWithNoInputIsMeasuredAgainOnEachUpdate() throws {
        let host = Host(rows: 0 ..< 150, header: true)
        defer { host.close() }
        let first = host.controller.chromeMeasures
        try #require(first >= 1, "the header was never measured")
        for move in 1 ... 10 {
            host.show(move * 5 ..< 150 + move * 5)
        }
        #expect(host.controller.chromeMeasures > first, "a header that may have changed was not measured again")
    }

    /// The reader near the window's older end (the last 10 pt of row 149 on screen); the move drops
    /// 50 rows above and brings 50 below, the first of them filling the screen. Unsized, the update measures them inside its layout pass;
    /// sized ahead, it measures none, and they lay out at the heights their own measure gives.
    /// The same with rows whose text wraps, at an accessibility text size: the size ahead is the
    /// cell's own measure, as a wrong one would be kept for the row for good.
    @Test(arguments: [false, true])
    func aWindowMoveWhoseRowsWereSizedAheadMeasuresNoneInsideItsUpdate(long: Bool) throws {
        let textSize: UIContentSizeCategory? = long ? .accessibilityExtraLarge : nil
        // Unsized: the control, so the sized case below can't pass for want of a measure to skip.
        let unsized = Host(rows: 0 ..< 150, long: long, textSize: textSize)
        unsized.scroll(toBottomOf: 149, showing: 10)
        let before = unsized.controller.updateRowMeasures
        unsized.controller.measuredIDs = []
        unsized.show(50 ..< 200)
        let measuredInside = unsized.controller.updateRowMeasures - before
        let broughtMeasured = (unsized.controller.measuredIDs ?? []).filter { $0 >= 150 }
        let shown = unsized.onScreen(150 ..< 200)
        let expected = shown.map { unsized.height(of: $0) }
        unsized.close()
        #expect(!shown.isEmpty, "no row the move brought is on screen")
        #expect(measuredInside > 0 && !broughtMeasured.isEmpty,
                "the move's update measured none of the rows it brought (\(measuredInside) measured inside): nothing to size ahead")

        let host = Host(rows: 0 ..< 150, long: long, textSize: textSize)
        defer { host.close() }
        host.scroll(toBottomOf: 149, showing: 10)
        let sizedBefore = host.controller.premeasures
        let sized = host.premeasure(150 ..< 200)
        #expect(sized == true, "sizing the rows ahead answered \(String(describing: sized))")
        #expect(host.controller.premeasures - sizedBefore == 50, "sized \(host.controller.premeasures - sizedBefore) of 50 rows ahead")
        host.controller.measuredIDs = []
        host.show(50 ..< 200)
        // Rows the move brought (150...199): none measured by SwiftUI, in the update or after it.
        let brought = (host.controller.measuredIDs ?? []).filter { $0 >= 150 }
        #expect(brought.isEmpty, "rows sized ahead were measured again: \(brought)")
        #expect(host.onScreen(150 ..< 200) == shown, "rows on screen \(host.onScreen(150 ..< 200)), unsized \(shown)")
        let heights = shown.map { host.height(of: $0) }
        #expect(zip(heights, expected).allSatisfy { abs($0 - $1) < 0.5 }, "rows sized ahead lay out at \(heights), measured \(expected)")
        if !long {
            #expect(zip(heights, shown.map { Row(id: $0).height }).allSatisfy { abs($0 - $1) < 0.5 },
                    "rows sized ahead lay out at \(heights)")
        }
    }

    /// A list that can't size rows ahead (no height cache) answers at once, sizing nothing: the
    /// model's move never waits on it.
    @Test func aListWithNoHeightCacheSizesNothingAhead() throws {
        let host = Host(rows: 0 ..< 150)
        defer { host.close() }
        host.controller.cachesHeights = false
        #expect(host.premeasure(150 ..< 200) == false, "the list did not answer that it sized nothing")
        #expect(host.controller.premeasures == 0)
    }

    /// A list that sizes rows ahead from its height cache gives its windowed model the sizing its
    /// moves wait for; one that can't (no height cache, the grouped look's list cells) gives it
    /// none, so the model's moves never wait on a sizing that always answers "not sized".
    @Test(arguments: ["plain", "noCache", "grouped"])
    func onlyAListThatSizesRowsAheadGivesTheModelItsSizing(_ kind: String) {
        // A first page on hand: the model is loaded as it is made (no async load before the run loop).
        let model = PagedListModel(direction: .down, source: Rows(), memory: .window(300))
        let list = PagedList(model) { RowView(row: $0) } empty: { Text("Nothing here") }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        switch kind {
        case "noCache": window.rootViewController = UIHostingController(rootView: list.pagedCachesHeights(false))
        case "grouped": window.rootViewController = UIHostingController(rootView: list.pagedAppearance(.insetGrouped))
        default: window.rootViewController = UIHostingController(rootView: list)
        }
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect((model.prepare != nil) == (kind == "plain"), "\(kind): sizing given \(model.prepare != nil)")
    }

    /// Sizing ahead takes only a frame's spare time: none in the frame after a late one, at most
    /// what is left before the deadline less a reserve, at most the slice.
    @Test func sizingAheadTakesOnlyAFramesSpareTime() {
        let host = Host(rows: 0 ..< 10)
        defer { host.close() }
        let list = type(of: host.controller)
        let frame = 1.0 / 60, slice = list.sizingSlice
        func budget(previous: Double, now: Double) -> Double {
            list.sizingBudget(frame: 10, deadline: 10 + frame, previousFrame: previous, now: 10 + now)
        }
        // An idle frame early on: the whole slice.
        #expect(budget(previous: 10 - frame, now: 0.001) == slice)
        // Late into the frame (its layout committed late): what is left before the deadline, less
        // the reserve.
        let late = frame - list.sizingReserve - 0.002
        #expect(abs(budget(previous: 10 - frame, now: late) - 0.002) < 1e-9)
        // Past that: nothing.
        #expect(budget(previous: 10 - frame, now: frame - list.sizingReserve / 2) == 0)
        // The frame after a late one (two frames since the last): nothing.
        #expect(budget(previous: 10 - 2 * frame, now: 0.001) == 0)
        // The first frame (no frame before it): the slice.
        #expect(budget(previous: 0, now: 0.001) == slice)
    }

    /// A row that fits the frame's spare time is sized; one dearer than any frame's spare time
    /// still is after 3 frames that sized nothing, given some time to spare, however dear it is.
    @Test func aRowDearerThanAnyFramesSpareTimeIsStillSized() {
        let host = Host(rows: 0 ..< 10)
        defer { host.close() }
        let list = type(of: host.controller)
        let slice = list.sizingSlice
        #expect(list.sizesRow(spent: 0, budget: slice, rowCost: 0.002, starvedFrames: 0))
        #expect(!list.sizesRow(spent: 0.003, budget: slice, rowCost: 0.002, starvedFrames: 0))
        // 20 ms a row, never within a frame's slice: after 3 starved frames, with a slice to spare.
        #expect(!list.sizesRow(spent: 0, budget: slice, rowCost: 0.020, starvedFrames: 2))
        #expect(list.sizesRow(spent: 0, budget: slice, rowCost: 0.020, starvedFrames: 3))
        #expect(list.sizesRow(spent: 0, budget: slice / 2, rowCost: 0.020, starvedFrames: 3))
        // No time to spare (the frame before ran late): nothing, however long it starved.
        #expect(!list.sizesRow(spent: 0, budget: 0, rowCost: 0.020, starvedFrames: 100))
    }
}
#endif
