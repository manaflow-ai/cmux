#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import Testing
import UIKit

/// I10-4: the agent chat transcript (a row engine's `.up` list) moved the row being read 1.67 pt after
/// an older page landed while a turn streamed below. The rows a landing's restore brings into view get
/// their cells, and size themselves, after the restore; one the layout does not correct for (cut by
/// the top edge) moved the reader with nothing to put it back: the place the update kept was taken from
/// the old viewport's cells, all above the reader's top edge, so it held no row. And the probe's trail kept only its
/// first 24 entries, so the move after the last restore never showed.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct PagedListLandingTailTests {
    struct Row: Identifiable, Equatable {
        let id: Int
        /// The height the layout lays the row out at until a cell measures it.
        var estimate: CGFloat = 60
        var text = ""
    }

    /// One column whose cells size themselves, with the transcript layout's rule: a row that changes
    /// height moves the offset with it only when it lies wholly above the reader's top edge (a row cut
    /// by the edge is left alone).
    final class SizingLayout: UICollectionViewLayout {
        var rows: [Row] = []
        var pending: [Row] = []
        /// Heights cells measured, by row id.
        var measured: [Int: CGFloat] = [:]
        weak var link: PagedListEngineLink?
        private var tops: [CGFloat] = []

        func height(_ row: Int) -> CGFloat { measured[rows[row].id] ?? rows[row].estimate }

        override func prepare() {
            super.prepare()
            var y: CGFloat = 0
            tops = rows.indices.map { row in
                defer { y += height(row) }
                return y
            }
        }

        override var collectionViewContentSize: CGSize {
            CGSize(width: collectionView?.bounds.width ?? 0, height: rows.indices.reduce(0) { $0 + height($1) })
        }

        override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
            rows.indices.compactMap { row in
                let attributes = attributes(row)
                return attributes.frame.intersects(rect) ? attributes : nil
            }
        }

        override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
            indexPath.item < rows.count ? attributes(indexPath.item) : nil
        }

        private func attributes(_ row: Int) -> UICollectionViewLayoutAttributes {
            let attributes = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: row, section: 0))
            attributes.frame = CGRect(x: 0, y: row < tops.count ? tops[row] : 0, width: collectionView?.bounds.width ?? 0, height: height(row))
            return attributes
        }

        override func shouldInvalidateLayout(forPreferredLayoutAttributes preferred: UICollectionViewLayoutAttributes,
                                             withOriginalAttributes original: UICollectionViewLayoutAttributes) -> Bool {
            let row = preferred.indexPath.item
            guard row < rows.count else { return false }
            return abs(preferred.size.height - height(row)) > 0.25
        }

        override func invalidationContext(forPreferredLayoutAttributes preferred: UICollectionViewLayoutAttributes,
                                          withOriginalAttributes original: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutInvalidationContext {
            let context = super.invalidationContext(forPreferredLayoutAttributes: preferred, withOriginalAttributes: original)
            let row = preferred.indexPath.item
            guard row < rows.count, let collectionView else { return context }
            let delta = preferred.size.height - height(row)
            let top = row < tops.count ? tops[row] : 0
            measured[rows[row].id] = preferred.size.height
            link?.sized(original, preferred.size.height)
            let visibleTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
            if link?.followsNewest == false, top + preferred.size.height - delta <= visibleTop {
                context.contentOffsetAdjustment = CGPoint(x: 0, y: delta)
                link?.corrected(delta, original)
            }
            return context
        }
    }

    /// A cell whose measure is its row's true height (`truth`).
    final class SizingCell: UICollectionViewCell {
        var truth: () -> CGFloat? = { nil }

        override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
            guard let height = truth(), let fitted = attributes.copy() as? UICollectionViewLayoutAttributes else { return attributes }
            fitted.size.height = height
            return fitted
        }
    }

    final class Engine: PagedListRowEngine {
        let column = SizingLayout()
        var pagedLayout: UICollectionViewLayout { column }
        /// Each row's true height, as its cell measures it (its estimate when absent).
        var truth: [Int: CGFloat] = [:]
        private lazy var registration = UICollectionView.CellRegistration<SizingCell, Int> { [unowned self] cell, _, id in
            cell.truth = { [unowned self] in self.truth[id] ?? self.column.rows.first { $0.id == id }?.estimate }
        }

        func attach(_ link: PagedListEngineLink) { column.link = link }

        func cell(for id: Int, at indexPath: IndexPath, in collectionView: UICollectionView) -> UICollectionViewCell {
            collectionView.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: id)
        }

        func willApply() {
            // A row whose value changed is laid out at its estimate until its cell measures it again.
            let old = Dictionary(column.rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for row in column.pending where old[row.id].map({ $0 != row }) ?? false {
                column.measured.removeValue(forKey: row.id)
            }
            column.rows = column.pending
        }

        func redraw(_ changed: [Int]) -> PagedListRedraw<Int> { PagedListRedraw(reconfigure: changed) }
    }

    /// The host's own scroll handling (``PagedListEngineList/delegate``).
    @MainActor final class ScrollSteps: NSObject, UICollectionViewDelegate, UICollectionViewDataSourcePrefetching {
        var step: (UIScrollView) -> Void = { _ in }
        func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {}
        func scrollViewDidScroll(_ scrollView: UIScrollView) { step(scrollView) }
    }

    @MainActor final class Host {
        let window: UIWindow
        let engine = Engine()
        let list: PagedListEngineList<Row>
        let steps = ScrollSteps()
        var rows: [Row]
        var following = true
        var collectionView: PagedListCollectionView { list.collectionView }

        init(count: Int = 120) {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let root = UIViewController()
            window.rootViewController = root
            list = PagedListEngineList(direction: .up, engine: engine)
            rows = (0 ..< count).map { Row(id: 1000 + $0) }
            collectionView.frame = CGRect(x: 0, y: 100, width: 402, height: 600)
            collectionView.contentInsetAdjustmentBehavior = .never
            root.view.addSubview(collectionView)
            window.makeKeyAndVisible()
            list.loadMore = {}
            list.follows = { [unowned self] in self.following }
            list.delegate = steps
            show()
            collectionView.contentOffset.y = max(0, collectionView.contentSize.height - collectionView.bounds.height)
            list.readerMoved()
            settle()
        }

        func show() {
            engine.column.pending = rows
            list.update(items: rows, edge: .more)
        }

        /// Frames: each a layout pass, a commit and a turn of the main run loop, spun here.
        func settle(_ frames: Int = 4) {
            for _ in 0 ..< frames {
                collectionView.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }

        /// The reader scrolls up to `offset` and leaves the newest end.
        func read(at offset: CGFloat) {
            following = false
            collectionView.contentOffset.y = offset
            list.readerMoved()
            settle()
        }

        func top(of id: Int) -> CGFloat? {
            guard let indexPath = list.indexPath(of: id),
                  let attributes = collectionView.layoutAttributesForItem(at: indexPath) else { return nil }
            return collectionView.convert(attributes.frame.origin, to: nil).y
        }

        func close() { window.isHidden = true }
    }

    /// The reader reads row 60 with row 59 cut by the top edge. An older page (40 rows, 2400 pt, four
    /// screens) lands above while the turn below the reader streams (row 62 grows), and row 59, as the
    /// restore brings it back into view, sizes itself 10/3 pt (ten pixels at 3x) off the height the
    /// layout holds. The layout leaves a cut row alone, so the list must put the reader back after that
    /// measure, in the next pass, from the place the update kept.
    @Test func aRowCutByTheTopEdgeThatSizesAfterALandingsRestoreMovesNothingTheReaderReads() throws {
        let host = Host()
        defer { host.close() }
        host.read(at: 59 * 60 + 30)
        let readerTop = try #require(host.top(of: 1060))
        let cutTop = try #require(host.top(of: 1059))
        #expect(cutTop < 100 - 0.5, "row 59 is not cut by the top edge: the test changes nothing")
        // Row 59's measure changes once the restore has moved the offset (its cell then comes back).
        var armed = false
        host.steps.step = { [unowned host] scrollView in
            guard !armed, scrollView.contentOffset.y > 59 * 60 + 30 + 1000 else { return }
            armed = true
            host.engine.truth[1059] = 60 + 10.0 / 3
        }
        // The turn below streams: row 62 grows.
        host.rows[62].text = "streamed"
        host.rows[62].estimate = 100
        host.engine.truth[1062] = 100 + 1.0 / 3
        let fromLayout = host.list.controller.anchorsFromLayout
        host.rows = (0 ..< 40).map { Row(id: 500 + $0) } + host.rows
        host.show()
        let afterUpdate = try #require(host.top(of: 1060))
        // The next frame's pass: every cell in view is laid out and sized.
        host.collectionView.layoutIfNeeded()
        CATransaction.flush()
        let afterPass = try #require(host.top(of: 1060))
        host.settle()
        let settled = try #require(host.top(of: 1060))
        #expect(host.list.controller.anchorsFromLayout > fromLayout, "the update took its place from the old viewport's cells, not the rows in view")
        #expect(armed, "the restore never moved the offset past the old viewport: the test changes nothing")
        #expect(abs((host.engine.column.measured[1059] ?? 0) - (60 + 10.0 / 3)) < 0.01,
                "row 59 never sized itself off its height: the test changes nothing")
        #expect(abs(afterUpdate - readerTop) <= 0.01, "the update moved the row being read \(afterUpdate - readerTop) pt")
        #expect(abs(afterPass - readerTop) <= 0.01, "the pass after the update moved the row being read \(afterPass - readerTop) pt")
        #expect(abs(settled - readerTop) <= 0.01, "the frames after the update moved the row being read \(settled - readerTop) pt")
    }

    /// The same landing with nothing sizing off its height: nothing moves.
    @Test func aLandingWhoseRowsAllKeepTheirHeightsMovesNothingTheReaderReads() throws {
        let host = Host()
        defer { host.close() }
        host.read(at: 59 * 60 + 30)
        let readerTop = try #require(host.top(of: 1060))
        host.rows = (0 ..< 40).map { Row(id: 500 + $0) } + host.rows
        host.show()
        host.settle()
        let settled = try #require(host.top(of: 1060))
        #expect(abs(settled - readerTop) <= 0.01, "an older page moved the row being read \(settled - readerTop) pt")
    }

    // MARK: The probe's trail

    @Test func theTrailKeepsItsFirstAndLastEntriesAndCountsWhatItDropped() {
        var trail = PagedListProbeTrail(head: 3, tail: 4)
        for n in 0 ..< 5 { trail.append("e\(n)") }
        #expect(trail.joined == "e0,e1,e2,e3,e4")
        for n in 5 ..< 12 { trail.append("e\(n)") }
        #expect(trail.count == 12)
        #expect(trail.dropped == 5)
        #expect(trail.joined == "e0,e1,e2,…+5…,e8,e9,e10,e11")
        trail.removeAll()
        #expect(trail.joined.isEmpty)
        trail.append("x")
        #expect(trail.joined == "x")
    }

    /// With a probe asking for the detail, an interval of more than 24 moves keeps its head and its
    /// tail: the last moves are there, after a marker for the ones dropped.
    @Test func aLongIntervalKeepsItsTailWithAProbeSet() {
        let head = 16, tail = 48
        let host = Host()
        defer { host.close() }
        host.read(at: 59 * 60 + 30)
        let probe = PagedListProbe()
        probe.shiftDetail = { _, _ in }
        host.list.probe = probe
        host.settle(1)
        // A pass of its own, no run loop turn after it: the interval starts here.
        host.collectionView.setNeedsLayout()
        host.collectionView.layoutIfNeeded()
        let base = host.collectionView.contentOffset.y
        for n in 1 ... 99 { host.collectionView.contentOffset.y = base + CGFloat(n) }
        host.collectionView.contentOffset.y = base + 99 + 7
        let trail = host.list.controller.probeTrail
        let entries = trail.components(separatedBy: ",")
        #expect(entries.count == head + 1 + tail, "the trail kept \(entries.count) entries: \(trail)")
        #expect(entries.dropFirst(head).first?.hasPrefix("…+") == true, "no marker after the head: \(trail)")
        #expect(entries.suffix(2) == ["n+1.0", "n+7.0"], "the last moves are not in the trail: \(trail)")
    }

    /// With the detail set and no frame-shift measure, a layout pass ends the interval: the next
    /// update's detail starts from there, not from when the probe was set.
    @Test func aPassEndsTheTrailsIntervalWithoutAFrameShiftMeasure() {
        let host = Host()
        defer { host.close() }
        host.read(at: 59 * 60 + 30)
        let probe = PagedListProbe()
        probe.shiftDetail = { _, _ in }
        host.list.probe = probe
        let base = host.collectionView.contentOffset.y
        for n in 1 ... 5 { host.collectionView.contentOffset.y = base + CGFloat(5 * n) }
        let before = host.list.controller.probeTrail
        host.collectionView.setNeedsLayout()
        host.collectionView.layoutIfNeeded()
        let after = host.list.controller.probeTrail
        #expect(before.contains("n+5.0"), "the moves were not noted: \(before)")
        #expect(!after.contains("n+5.0"), "a pass left the moves before it in the trail: \(after)")
    }

    /// With no probe detail set the list notes nothing, as before.
    @Test func noProbeDetailNotesNothing() {
        let host = Host()
        defer { host.close() }
        host.read(at: 59 * 60 + 30)
        let base = host.collectionView.contentOffset.y
        for n in 1 ... 40 { host.collectionView.contentOffset.y = base + CGFloat(n) }
        #expect(host.list.controller.probeTrail.isEmpty)
    }
}
#endif
