#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// The top of a `.down` list read at its newest end (verify/paged-list.md, "The top edge"; lib request
/// I9-3). Home on PagedList measured a 120 pt unexplained shift at its top
/// (`trail=n+60.0`, `insetTop=0.0`): the list sat inside the safe area, so the navigation bar's search
/// drawer collapsing moved the list's frame up 60 pt while the search's tuck scrolled it another 60.
/// These pin the rule that keeps that top still: at its newest end the list rides its top edge (a
/// drawer, a banner, the refresh slot), and the measure explains exactly the edge's move, by value.
/// The list keeps the screen's safe area (a banner covers no row).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct PagedListTopEdgeTests {
    struct Row: Identifiable, Equatable {
        let id: Int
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
        let probe = PagedListProbe()
        var rows = (0 ..< 100).map { Row(id: $0) }
        var worst: CGFloat = 0
        var worstDetail = ""
        var samples = 0
        var list: PagedListCollectionView { controller.collectionView }

        init() {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let root = UIViewController()
            window.rootViewController = root
            controller = PagedListController(direction: .down, row: { RowView(row: $0) },
                                             edgeView: { _, _ in AnyView(EmptyView()) })
            controller.collectionView.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
            root.view.addSubview(controller.collectionView)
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

        /// Lets layout passes and display frames run.
        func settle() {
            for _ in 0 ..< 9 {
                list.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }

        func measure() {
            worst = 0
            worstDetail = ""
            samples = 0
        }

        /// How far the list is from its newest end (0: the newest rows are right under its top edge).
        var fromTop: CGFloat { list.contentOffset.y + list.adjustedContentInset.top }

        /// A row arrives at the top, as a conversation that posts does on Home.
        func arrive(_ id: Int) {
            rows.insert(Row(id: id), at: 0)
            controller.update(items: rows, edge: .end)
        }
    }

    /// The top inset moves while the list slides to rows that arrived at its newest end: the slide's
    /// moves are the list's own and the inset moved no row, so nothing reads as a shift (the inset's
    /// move is explained only when the offset went with it), and the slide ends at the new top.
    @Test func anInsetMovingMidSlideIsNoShift() {
        let host = Host()
        defer { host.window.isHidden = true }
        host.controller.animatesNewest = true
        host.measure()
        host.arrive(1000)
        host.arrive(1001)
        // One frame into the slide.
        host.list.layoutIfNeeded()
        CATransaction.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        host.list.contentInset.top += 54
        for _ in 0 ..< 40 {
            host.settle()
            if abs(host.fromTop) < 0.5 { break }
        }
        #expect(abs(host.fromTop) < 0.5, "the slide ended \(host.fromTop) pt from the new top")
        #expect(abs(host.worst) <= 0.5, "a row being read moved \(host.worst) pt as the inset moved mid-slide: \(host.worstDetail)")
    }

    /// A drawer or a banner that opens over the top of a list read at its newest end (the top inset
    /// grows): the newest rows go down with the edge, nothing covers them. The search's tuck (the list
    /// scrolled by the drawer's height, then the drawer collapses by as much, as `PullDownSearch` does
    /// on launch): the rows go up with the edge and no further. On base the tuck measured as a shift of
    /// the drawer's height (`n+54`).
    @Test func theNewestRowsRideTheTopEdge() {
        let host = Host()
        defer { host.window.isHidden = true }
        #expect(abs(host.fromTop) < 0.5)
        host.measure()

        // The drawer opens: 54 pt more at the top.
        host.list.contentInset.top += 54
        host.settle()
        #expect(abs(host.fromTop) < 0.5, "the newest rows are \(host.fromTop) pt from the top edge after it moved down")
        #expect(abs(host.worst) <= 0.5, "a row being read moved \(host.worst) pt as the drawer opened: \(host.worstDetail)")

        // The tuck: scrolled by the drawer's height, and the drawer collapses in the same turn.
        host.measure()
        host.list.contentOffset.y += 54
        host.list.contentInset.top -= 54
        host.settle()
        #expect(abs(host.fromTop) < 0.5, "the newest rows are \(host.fromTop) pt from the top edge after the tuck")
        #expect(abs(host.worst) <= 0.5, "a row being read moved \(host.worst) pt in the tuck: \(host.worstDetail)")
        #expect(host.controller.followsNewest)
    }

    /// Home's case as it happened (`trail=n+60.0 insetTop=0.0`): the list keeps
    /// the screen's safe area, so the navigation bar's search drawer collapsing moves the list's frame
    /// up (and makes it taller) while the search's tuck scrolls it by the drawer's height in the same
    /// turn. The newest rows ride the frame's top edge: they end right under it, and no frame moves them
    /// beyond the edge's own move. On base the rows went up twice the drawer's height.
    @Test func theNewestRowsRideAFrameThatMoves() {
        let host = Host()
        defer { host.window.isHidden = true }
        host.list.frame = CGRect(x: 0, y: 116 + 60, width: 402, height: 874 - 116 - 60)
        host.settle()
        #expect(abs(host.fromTop) < 0.5)
        host.measure()
        // The tuck and the drawer's collapse, in one turn.
        host.list.contentOffset.y += 60
        host.list.frame = CGRect(x: 0, y: 116, width: 402, height: 874 - 116)
        host.settle()
        #expect(abs(host.fromTop) < 0.5, "the newest rows are \(host.fromTop) pt from the top edge after the drawer collapsed")
        #expect(abs(host.worst) <= 0.5, "a row being read moved \(host.worst) pt as the drawer collapsed: \(host.worstDetail)")
        #expect(host.controller.followsNewest)
    }

    /// The list's frame moving under a finger (the bar's drawer collapsing as the person drags) moves
    /// its rows by exactly that much: the measure explains the frame's move and reads no shift.
    @Test func aFrameMoveUnderAFingerIsNoShift() {
        let host = Host()
        defer { host.window.isHidden = true }
        host.list.frame = CGRect(x: 0, y: 176, width: 402, height: 874 - 176)
        host.settle()
        host.list.tracksInTests = true
        host.settle()
        host.measure()
        host.list.frame = CGRect(x: 0, y: 116, width: 402, height: 874 - 116)
        host.settle()
        #expect(host.samples > 0, "no interval was measured across the frame's move")
        #expect(abs(host.worst) <= 0.5, "a frame move under a finger read as a \(host.worst) pt shift: \(host.worstDetail)")
        host.list.tracksInTests = false
    }

    /// The frame's move is explained by its value and nothing more: an offset jump the finger did not
    /// make (20 pt, in the same interval as a 60 pt frame move under the finger) still reads as 20 pt.
    @Test func aFrameMoveExplainsOnlyItsOwnDistance() {
        let host = Host()
        defer { host.window.isHidden = true }
        host.list.frame = CGRect(x: 0, y: 176, width: 402, height: 874 - 176)
        host.settle()
        host.list.tracksInTests = true
        host.settle()
        host.measure()
        host.list.frame = CGRect(x: 0, y: 116, width: 402, height: 874 - 116)
        // Not the finger's: the jump comes between its moves, as UIKit's own would.
        host.list.tracksInTests = false
        host.list.contentOffset.y += 20
        host.list.tracksInTests = true
        host.settle()
        #expect(abs(abs(host.worst) - 20) <= 0.5, "a 20 pt jump beside a 60 pt frame move read as \(host.worst) pt: \(host.worstDetail)")
        host.list.tracksInTests = false
    }

    /// A reader away from the newest end is not carried by the top edge: the rows they read stay
    /// where they are on screen when a banner opens above them.
    @Test func aReaderAwayDoesNotRideTheTopEdge() throws {
        let host = Host()
        defer { host.window.isHidden = true }
        host.list.tracksInTests = true
        for _ in 0 ..< 3 {
            let minY = try #require(host.list.layoutAttributesForItem(at: IndexPath(item: 40, section: 0))?.frame.minY)
            host.list.contentOffset.y = minY - host.list.adjustedContentInset.top
            host.settle()
        }
        host.list.tracksInTests = false
        host.settle()
        #expect(!host.controller.followsNewest)
        let before = try #require(host.list.layoutAttributesForItem(at: IndexPath(item: 41, section: 0)).map { host.list.convert($0.frame.origin, to: nil).y })
        host.list.contentInset.top += 54
        host.settle()
        let after = try #require(host.list.layoutAttributesForItem(at: IndexPath(item: 41, section: 0)).map { host.list.convert($0.frame.origin, to: nil).y })
        #expect(abs(after - before) <= 0.5, "the row being read moved \(after - before) pt when the top edge moved")
    }

    /// The list keeps the screen's top safe area, its bars and a banner the screen puts over it
    /// (`safeAreaInset`, as `cmuxMobileBanner`): the first row shows right under them, none covered.
    /// Both hostings: the plain list, and the host a newest-rows indicator brings. (A first version of
    /// the I9-3 fix put the list under the bars, and a banner then covered the first row.)
    @Test(arguments: zip([false, true, false, true], [false, false, true, true]))
    func aBannerAndTheBarsCoverNoRow(indicator: Bool, banner: Bool) async throws {
        let rows = (0 ..< 40).map { Row(id: $0) }
        let list = PagedList(direction: .down, items: rows, phase: .loaded, edge: .end, loadMore: {}, retry: {}) { row in
            RowView(row: row)
        } empty: {
            EmptyView()
        }
        let shown = indicator ? list.pagedNewestIndicator { newest in PagedListNewestPill(newest, direction: .down) } : list
        let bannerHeight: CGFloat = banner ? 50 : 0
        let host = UIHostingController(rootView: NavigationStack {
            shown
                .safeAreaInset(edge: .top, spacing: 0) {
                    if banner { Color.orange.frame(height: bannerHeight) }
                }
                .navigationTitle("Home")
                .navigationBarTitleDisplayMode(.inline)
        })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        // Until the list has drawn, the bars and the banner reached its inset, and its first row
        // stands still for two frames.
        var found: PagedListCollectionView?
        var lastTop: CGFloat?
        for _ in 0 ..< 120 {
            try? await Task.sleep(for: .milliseconds(16))
            window.layoutIfNeeded()
            CATransaction.flush()
            found = Self.list(in: host.view)
            guard let found, found.numberOfSections > 0, found.adjustedContentInset.top > 0,
                  let first = found.layoutAttributesForItem(at: IndexPath(item: 0, section: 0)) else { continue }
            let top = found.convert(first.frame.origin, to: nil).y
            if let lastTop, abs(top - lastTop) < 0.01 { break }
            lastTop = top
        }
        let collection = try #require(found, "the PagedList draws its collection view")
        let navigationBar = try #require(Self.navigationBar(in: window), "the screen has a navigation bar")
        let bar = navigationBar.convert(navigationBar.bounds, to: nil).maxY
        #expect(bar > 40, "the navigation bar ends at \(bar) pt")
        // The first row shows right under the bar (and the banner).
        let first = try #require(collection.layoutAttributesForItem(at: IndexPath(item: 0, section: 0)))
        let firstTop = collection.convert(first.frame.origin, to: nil).y
        // Where each part of the top edge stood (frame, safe area, insets, offset), for a failure.
        let frameTop = collection.convert(CGPoint.zero, to: nil).y
        let dump = "listFrameTop=\(frameTop) listHeight=\(collection.bounds.height) safeTop=\(collection.safeAreaInsets.top) "
            + "contentInsetTop=\(collection.contentInset.top) adjustedTop=\(collection.adjustedContentInset.top) "
            + "offsetY=\(collection.contentOffset.y) insetBehavior=\(collection.contentInsetAdjustmentBehavior.rawValue) "
            + "hostSafeTop=\(host.view.safeAreaInsets.top) barMaxY=\(bar) barHeight=\(navigationBar.bounds.height) firstRowY=\(firstTop)"
        #expect(abs(firstTop - (bar + bannerHeight)) <= 0.5, "the first row's top is at \(firstTop), the bar and banner end at \(bar + bannerHeight): \(dump)")
    }

    private static func navigationBar(in view: UIView) -> UINavigationBar? {
        if let bar = view as? UINavigationBar, !bar.isHidden { return bar }
        for sub in view.subviews { if let bar = navigationBar(in: sub) { return bar } }
        return nil
    }

    private static func list(in view: UIView) -> PagedListCollectionView? {
        if let list = view as? PagedListCollectionView { return list }
        for sub in view.subviews { if let list = list(in: sub) { return list } }
        return nil
    }
}
#endif
