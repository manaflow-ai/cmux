#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import Testing
import UIKit

/// A list whose rows an engine lays out and draws (``PagedListRowEngine``, the agent chat's
/// transcript): the list keeps a reader away from the newest end in place, counts what arrives while
/// they are away, leaves the newest end to its host, applies no snapshot for rows the engine drew in
/// place, and reads the older page ahead of the reader.
@MainActor
@Suite(.serialized) struct PagedListRowEngineTests {
    struct Row: Identifiable, Equatable {
        let id: Int
        var height: CGFloat = 60
        var text = ""
    }

    /// One column of rows at their items' heights: the transcript's layout in miniature. A row above
    /// the reader that changes height moves the offset with it, as the transcript's layout does.
    final class ColumnLayout: UICollectionViewLayout {
        var rows: [Row] = []
        var pending: [Row] = []
        weak var link: PagedListEngineLink?
        private var tops: [CGFloat] = []

        override func prepare() {
            super.prepare()
            var y: CGFloat = 0
            tops = rows.map { row in
                defer { y += row.height }
                return y
            }
        }

        override var collectionViewContentSize: CGSize {
            CGSize(width: collectionView?.bounds.width ?? 0, height: rows.reduce(0) { $0 + $1.height })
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
            attributes.frame = CGRect(x: 0, y: row < tops.count ? tops[row] : 0, width: collectionView?.bounds.width ?? 0, height: rows[row].height)
            return attributes
        }

        /// Row `id` grows to `height` as a cell's measure would: above the reader, the offset moves with it.
        func resize(_ id: Int, to height: CGFloat) {
            guard let row = rows.firstIndex(where: { $0.id == id }), let collectionView else { return }
            let before = attributes(row)
            let delta = height - rows[row].height
            rows[row].height = height
            pending = rows
            let context = UICollectionViewLayoutInvalidationContext()
            let readerTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
            if before.frame.minY < readerTop - 0.5, link?.followsNewest == false {
                context.contentOffsetAdjustment = CGPoint(x: 0, y: delta)
                link?.corrected(delta, before)
            }
            link?.sized(before, height)
            invalidateLayout(with: context)
        }

        /// Row `id` changes height the way a host's own move does (a fold it drives): no correction,
        /// only a layout pass. Whether the reader stays put is the list's doing.
        func fold(_ id: Int, to height: CGFloat) {
            guard let row = rows.firstIndex(where: { $0.id == id }) else { return }
            rows[row].height = height
            pending = rows
            invalidateLayout()
        }
    }

    final class Engine: PagedListRowEngine {
        let column = ColumnLayout()
        var pagedLayout: UICollectionViewLayout { column }
        private let registration = UICollectionView.CellRegistration<UICollectionViewCell, Int> { cell, _, id in
            cell.contentView.backgroundColor = id.isMultiple(of: 2) ? .systemGray5 : .systemGray6
        }
        var redrawnInPlace: [Int] = []
        var reconfigureChanged = false
        var reloadChangedToo = false

        func attach(_ link: PagedListEngineLink) { column.link = link }

        func cell(for id: Int, at indexPath: IndexPath, in collectionView: UICollectionView) -> UICollectionViewCell {
            collectionView.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: id)
        }

        func willApply() { column.rows = column.pending }

        func redraw(_ changed: [Int]) -> PagedListRedraw<Int> {
            if reloadChangedToo { return PagedListRedraw(reconfigure: changed, reload: changed) }
            if reconfigureChanged { return PagedListRedraw(reconfigure: changed) }
            redrawnInPlace += changed
            return .inPlace
        }

        /// The screen gives the list new rows: the engine stages them for its layout.
        func stage(_ rows: [Row]) { column.pending = rows }
    }

    /// A host's own scroll handling (``PagedListEngineList/delegate``).
    @MainActor final class ScrollSteps: NSObject, UICollectionViewDelegate, UICollectionViewDataSourcePrefetching {
        let step: () -> Void
        init(_ step: @escaping () -> Void) { self.step = step }
        func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {}
        func scrollViewDidScroll(_ scrollView: UIScrollView) { step() }
    }

    @MainActor final class Host {
        let window: UIWindow
        let engine = Engine()
        let list: PagedListEngineList<Row>
        var rows: [Row]
        var loads = 0
        var following = true
        var collectionView: PagedListCollectionView { list.collectionView }

        init(count: Int = 60, edge: PagedListEdge = .end) {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let root = UIViewController()
            window.rootViewController = root
            list = PagedListEngineList(direction: .up, engine: engine)
            rows = (0 ..< count).map { Row(id: 1000 + $0) }
            collectionView.frame = CGRect(x: 0, y: 100, width: 402, height: 600)
            collectionView.contentInsetAdjustmentBehavior = .never
            root.view.addSubview(collectionView)
            window.makeKeyAndVisible()
            list.loadMore = { [unowned self] in self.loads += 1 }
            list.follows = { [unowned self] in self.following }
            show(edge: edge)
            // The host opens on the newest row and follows it.
            collectionView.contentOffset.y = max(0, collectionView.contentSize.height - collectionView.bounds.height)
            list.readerMoved()
            settle()
        }

        func show(edge: PagedListEdge = .end, newerEdge: PagedListEdge = .end) {
            engine.stage(rows)
            list.update(items: rows, edge: edge, newerEdge: newerEdge)
        }

        func settle() {
            for _ in 0 ..< 4 {
                collectionView.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }

        /// The host's reader scrolls up to row `index`'s top and leaves the newest end.
        func read(_ index: Int) {
            following = false
            collectionView.contentOffset.y = CGFloat(index) * 60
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

    @Test func anOlderPageAboveAReaderMovesNothingTheyRead() throws {
        let host = Host()
        defer { host.close() }
        host.read(20)
        let before = try #require(host.top(of: 1020))
        host.rows = (0 ..< 40).map { Row(id: 500 + $0) } + host.rows
        host.show()
        host.settle()
        let after = try #require(host.top(of: 1020))
        #expect(abs(after - before) <= 0.5, "an older page moved the row being read \(after - before) pt")
    }

    @Test func aRowAboveTheReaderThatGrowsAtRestMovesNothingTheyRead() throws {
        let host = Host()
        defer { host.close() }
        host.read(20)
        // The list keeps the engine's link (the layout holds it weakly): the layout's correction reaches
        // the shift measure, and it moves the offset once.
        #expect(host.engine.column.link != nil, "the engine's link was freed: no correction or size reaches the list")
        let offset = host.collectionView.contentOffset.y
        let before = try #require(host.top(of: 1022))
        host.engine.column.resize(1010, to: 300)
        host.settle()
        let after = try #require(host.top(of: 1022))
        #expect(abs(after - before) <= 0.5, "a row above that grew moved the row being read \(after - before) pt")
        #expect(abs(host.collectionView.contentOffset.y - offset - 240) <= 0.5, "the 240 pt growth moved the offset \(host.collectionView.contentOffset.y - offset) pt")
    }

    @Test func aRowThatChangesHeightAboveTheReaderInAnUpdateMovesNothingTheyRead() throws {
        let host = Host()
        defer { host.close() }
        host.read(20)
        let before = try #require(host.top(of: 1022))
        host.rows[10].height = 240
        host.rows[10].text = "grew"
        host.show()
        host.settle()
        let after = try #require(host.top(of: 1022))
        #expect(abs(after - before) <= 0.5, "an update that grew a row above moved the row being read \(after - before) pt")
    }

    @Test func rowsThatArriveWhileTheReaderIsAwayCountAndAJumpClearsThem() {
        let host = Host()
        defer { host.close() }
        host.read(10)
        host.rows += (0 ..< 3).map { Row(id: 2000 + $0) }
        host.show()
        host.settle()
        #expect(host.list.newest.unseen == 3)
        #expect(host.list.newest.isAway)
        // The host's jump: it follows again, moves to the newest row and says it moved the reader.
        // Flipping `follows` alone is read at no update, layout pass or scroll step (the red at
        // d28df55a): the jump is what the list hears.
        host.following = true
        host.collectionView.contentOffset.y = max(0, host.collectionView.contentSize.height - host.collectionView.bounds.height)
        host.list.readerMoved()
        host.settle()
        #expect(host.list.newest.unseen == 0)
    }

    @Test func aJumpThatMovesNoOffsetStillClearsTheArrivals() {
        let host = Host()
        defer { host.close() }
        // The reader stays at the newest end while the host stops following (a find held the rows),
        // and rows arrive: the host's jump back moves no offset, so no scroll step reads it.
        host.following = false
        host.list.readerMoved()
        host.rows += (0 ..< 2).map { Row(id: 4000 + $0) }
        host.show()
        host.settle()
        #expect(host.list.newest.unseen == 2)
        host.following = true
        host.list.readerMoved()
        #expect(host.list.newest.unseen == 0)
    }

    @Test func rowsThatArriveWhileTheHostFollowsCountNothingAndMoveNothing() {
        let host = Host()
        defer { host.close() }
        let offset = host.collectionView.contentOffset.y
        host.rows += [Row(id: 3000)]
        host.show()
        host.settle()
        #expect(host.list.newest.unseen == 0)
        // The host moves to the newest row itself: the list leaves the offset alone.
        #expect(abs(host.collectionView.contentOffset.y - offset) <= 0.5)
    }

    @Test func aRowTheEngineDrawsInPlaceAppliesNoSnapshot() {
        let host = Host()
        defer { host.close() }
        let applies = host.list.snapshotApplies
        host.rows[59].text = "a streamed token"
        host.show()
        host.settle()
        #expect(host.engine.redrawnInPlace == [1059])
        #expect(host.list.snapshotApplies == applies)
        host.engine.reconfigureChanged = true
        host.rows[59].text = "another token"
        host.show()
        host.settle()
        #expect(host.list.snapshotApplies == applies + 1)
    }

    @Test func theOlderPageIsAskedForAheadOfTheReader() {
        let host = Host(count: 60, edge: .more)
        defer { host.close() }
        #expect(host.loads == 0, "the reader opens 6 screens below the oldest row")
        host.following = false
        host.collectionView.contentOffset.y = 600
        host.list.readerMoved()
        host.settle()
        #expect(host.loads > 0, "within 2 screens of the oldest row the older page is asked for")
    }

    @Test func rowsReadBackAtTheNewerEdgeAreNotArrivalsButRowsBeyondTheWindowAre() {
        let host = Host()
        defer { host.close() }
        host.read(10)
        // The host spilled its newest rows to disk: the newer edge reads more.
        host.show(newerEdge: .more)
        host.settle()
        // The reader scrolls down and the host reads rows back at the bottom: not new.
        host.rows += (0 ..< 3).map { Row(id: 5000 + $0) }
        host.show(newerEdge: .more)
        host.settle()
        #expect(host.list.newest.unseen == 0, "rows read back at the newer edge counted as arrivals")
        // Rows that land behind the window are the host's to count.
        host.list.beyondWindow = 4
        #expect(host.list.newest.unseen == 4)
        host.list.beyondWindow = 0
        #expect(host.list.newest.unseen == 0)
    }

    @Test func theNewerPageIsAskedForOnlyWhileTheNewerEdgeHasMore() {
        let host = Host()
        defer { host.close() }
        var newer = 0
        host.list.loadNewer = { newer += 1 }
        let bottom = max(0, host.collectionView.contentSize.height - host.collectionView.bounds.height)
        // At `.end` the newest rows are all in the list: a reader near the bottom asks for nothing.
        host.read(10)
        host.collectionView.contentOffset.y = bottom - 300
        host.list.readerMoved()
        host.settle()
        #expect(newer == 0, "the newer page was asked for at `.end`")
        // At `.more`, far above the bottom (4 screens) nothing is asked for yet.
        host.read(10)
        host.show(newerEdge: .more)
        host.settle()
        #expect(newer == 0, "4 screens above the newest row shown the newer page was asked for")
        // Within 2 screens of the bottom it is.
        host.collectionView.contentOffset.y = bottom - 300
        host.list.readerMoved()
        host.settle()
        #expect(newer > 0, "within 2 screens of the newest row shown the newer page was not asked for")
    }

    @Test func aHeldPlaceKeepsNothingUntilItIsLetGo() throws {
        let host = Host()
        defer { host.close() }
        host.read(20)
        host.list.holdsPlace = true
        // The host opens a fold above the reader itself: the list leaves the rows where the fold puts
        // them (the offset stays, the row being read moves down with the fold).
        let offset = host.collectionView.contentOffset.y
        let before = try #require(host.top(of: 1022))
        host.engine.column.fold(1005, to: 200)
        host.settle()
        #expect(abs(host.collectionView.contentOffset.y - offset) <= 0.5, "the list moved the offset during a hold (\(host.collectionView.contentOffset.y - offset) pt)")
        let held = try #require(host.top(of: 1022))
        #expect(abs(held - before - 140) <= 0.5, "the fold moved the row being read \(held - before) pt, not 140")
        // Let go: the place is taken where the rows are, and the next fold above keeps it there.
        host.list.holdsPlace = false
        host.engine.column.fold(1006, to: 200)
        host.settle()
        let after = try #require(host.top(of: 1022))
        #expect(abs(after - held) <= 0.5, "after the hold the place is kept where the host left it (moved \(after - held) pt)")
    }

    @Test func theIndicatorsJumpLeavesTheNewestEndToTheHost() {
        let host = Host()
        defer { host.close() }
        host.read(10)
        let offset = host.collectionView.contentOffset.y
        host.list.newest.jump()
        host.settle()
        #expect(abs(host.collectionView.contentOffset.y - offset) <= 0.5, "the list moved a host's offset on jump (\(host.collectionView.contentOffset.y - offset) pt)")
    }

    @Test func followingAgainInTheHostsScrollStepTellsTheHost() {
        let host = Host()
        defer { host.close() }
        host.read(10)
        host.rows += (0 ..< 2).map { Row(id: 6000 + $0) }
        host.show()
        host.settle()
        #expect(host.list.newest.unseen == 2)
        var told = 0
        host.list.newestChanged = { told += 1 }
        // The host scrolls back down and decides in its own handling of that step that it follows
        // again: after the list's handling of the step ran.
        let steps = ScrollSteps { [unowned host] in
            if host.collectionView.pagedScreensToNewest(.up) < 0.01 { host.following = true }
        }
        host.list.delegate = steps
        host.collectionView.contentOffset.y = max(0, host.collectionView.contentSize.height - host.collectionView.bounds.height)
        #expect(host.following)
        #expect(host.list.newest.unseen == 0)
        #expect(told == 1, "the host was told \(told) times that the arrivals were cleared")
        // The list holds its delegate weakly.
        withExtendedLifetime(steps) {}
    }

    @Test func aRowTheEngineBothReloadsAndReconfiguresIsReloadedOnce() {
        let host = Host()
        defer { host.close() }
        let applies = host.list.snapshotApplies
        host.engine.reloadChangedToo = true
        host.rows[59].text = "a new kind of cell"
        host.show()
        host.settle()
        // The snapshot raises on an id both reloaded and reconfigured: it got here.
        #expect(host.list.snapshotApplies == applies + 1)
    }

    /// Review of #73142, finding 2: rows at the end close while the reader is there and away from the
    /// newest row (a tool group folding), so the host clamps the offset to the content's end in its pass.
    /// The update's restore ran after that clamp and put the offset back past the end: a blank band over
    /// the composer until the next drag.
    @Test func aHostThatClampsToTheEndInsideAnUpdateIsNotUndone() {
        let host = Host()
        defer { host.close() }
        let collectionView = host.collectionView
        func end() -> CGFloat { max(0, collectionView.contentSize.height - collectionView.bounds.height) }
        host.following = false
        collectionView.contentOffset.y = end()
        host.list.readerMoved()
        host.settle()
        var clamps = 0
        collectionView.onLayout = { [unowned host, unowned collectionView] in
            let end = max(0, collectionView.contentSize.height - collectionView.bounds.height)
            guard collectionView.contentOffset.y > end + 0.5 else { return }
            clamps += 1
            collectionView.contentOffset.y = end
            host.list.readerMoved()
        }
        defer { collectionView.onLayout = nil }
        host.rows[58].height = 20
        host.rows[59].height = 20
        host.show()
        // The update's own restore left the host's clamp alone (no later pass needed to clamp again).
        #expect(abs(collectionView.contentOffset.y - end()) <= 0.5, "after the update the offset is \(collectionView.contentOffset.y - end()) pt past the end")
        #expect(clamps >= 1, "the host never clamped: the update left the offset inside the content")
        host.settle()
        #expect(abs(collectionView.contentOffset.y - end()) <= 0.5, "the offset is \(collectionView.contentOffset.y - end()) pt past the end")
    }

    /// Re-review of #73142, finding 1: the same clamp when the update also removes a row, so the rows
    /// go in by a snapshot apply (its own layout pass) rather than an in-place redraw.
    @Test func aHostThatClampsToTheEndInsideASnapshotUpdateIsNotUndone() {
        let host = Host()
        defer { host.close() }
        let collectionView = host.collectionView
        func end() -> CGFloat { max(0, collectionView.contentSize.height - collectionView.bounds.height) }
        host.following = false
        collectionView.contentOffset.y = end()
        host.list.readerMoved()
        host.settle()
        var clamps = 0
        collectionView.onLayout = { [unowned host, unowned collectionView] in
            let end = max(0, collectionView.contentSize.height - collectionView.bounds.height)
            guard collectionView.contentOffset.y > end + 0.5 else { return }
            clamps += 1
            collectionView.contentOffset.y = end
            host.list.readerMoved()
        }
        defer { collectionView.onLayout = nil }
        let applies = host.list.snapshotApplies
        host.rows[58].height = 20
        host.rows.removeLast()
        host.show()
        #expect(abs(collectionView.contentOffset.y - end()) <= 0.5, "after the update the offset is \(collectionView.contentOffset.y - end()) pt past the end")
        #expect(clamps >= 1, "the host never clamped: the update left the offset inside the content")
        host.settle()
        #expect(host.list.snapshotApplies == applies + 1, "the update applied no snapshot: the test missed its path")
        #expect(abs(collectionView.contentOffset.y - end()) <= 0.5, "the offset is \(collectionView.contentOffset.y - end()) pt past the end")
    }

    /// Re-review of #73142, finding 3: a host that never sets `follows` is away from the newest row,
    /// so arrivals count instead of the list silently treating it as following.
    @Test func aHostWithNoFollowsCountsArrivals() {
        let host = Host()
        defer { host.close() }
        host.read(10)
        host.list.follows = nil
        host.rows += (0 ..< 2).map { Row(id: 7000 + $0) }
        host.show()
        host.settle()
        #expect(host.list.newest.unseen == 2)
    }

    /// A host that holds the place while a fold closes: the update keeps nothing, the host's glide stays.
    @Test func anUpdateWhileTheHostHoldsThePlaceKeepsNothing() {
        let host = Host()
        defer { host.close() }
        host.read(20)
        host.list.holdsPlace = true
        let offset = host.collectionView.contentOffset.y
        host.rows[5].height = 200
        host.show()
        host.settle()
        #expect(abs(host.collectionView.contentOffset.y - offset) <= 0.5, "a held place was kept by the update (offset moved \(host.collectionView.contentOffset.y - offset) pt)")
        host.list.holdsPlace = false
    }

    /// Re-review of #73142: an older page that lands while the host holds the place (a fold opening
    /// as the read-ahead page arrives) still leaves the row being read where it was.
    @Test func anOlderPageThatLandsWhileTheHostHoldsThePlaceMovesNothingTheyRead() throws {
        let host = Host()
        defer { host.close() }
        host.read(20)
        host.list.holdsPlace = true
        let before = try #require(host.top(of: 1022))
        host.rows = (0 ..< 30).map { Row(id: 500 + $0) } + host.rows
        host.show()
        host.settle()
        let after = try #require(host.top(of: 1022))
        #expect(abs(after - before) <= 0.5, "a page that landed during a hold moved the row being read \(after - before) pt")
        host.list.holdsPlace = false
    }

    @Test func aHostThatMovesTheRowsIsNotUndoneByTheNextPass() throws {
        let host = Host()
        defer { host.close() }
        host.read(20)
        // A jump the host makes (no readerMoved): the next layout pass keeps the new place.
        host.collectionView.contentOffset.y = 30 * 60
        host.collectionView.setNeedsLayout()
        host.settle()
        #expect(abs(host.collectionView.contentOffset.y - 30 * 60) <= 0.5, "the pass put the reader back to \(host.collectionView.contentOffset.y)")
        let before = try #require(host.top(of: 1032))
        host.engine.column.resize(1010, to: 200)
        host.settle()
        let after = try #require(host.top(of: 1032))
        #expect(abs(after - before) <= 0.5, "the row read after the jump moved \(after - before) pt")
    }
}
#endif
