#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// The top of a `.down` list read at its newest end (verify/paged-list.md, "The top edge"; lib request
/// I9-3). Home on PagedList measured a 120 pt unexplained shift at its top (fleet step f2090f9e,
/// `trail=n+60.0`, `insetTop=0.0`): the list sat inside the safe area, so the navigation bar's search
/// drawer collapsing moved the list's frame up 60 pt while the search's tuck scrolled it another 60.
/// These pin the three rules that keep that top still: the list goes under the bars; at its newest end
/// it rides its top edge (a drawer, a banner, the refresh slot); and its header changing height there
/// slides like rows arriving, never pushing the rows below in one frame.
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

    /// The header's height, read by its view on each draw (Home's tiles showing a preview bubble).
    @MainActor final class Chrome {
        var headerHeight: CGFloat = 480
    }

    @MainActor final class Host {
        let window: UIWindow
        let controller: PagedListController<Row, RowView>
        let chrome = Chrome()
        let probe = PagedListProbe()
        var rows = (0 ..< 100).map { Row(id: $0) }
        var worst: CGFloat = 0
        var worstDetail = ""
        var samples = 0
        var list: PagedListCollectionView { controller.collectionView }

        init(header: Bool) {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let root = UIViewController()
            window.rootViewController = root
            controller = PagedListController(direction: .down, row: { RowView(row: $0) },
                                             edgeView: { _, _ in AnyView(EmptyView()) })
            if header {
                let chrome = chrome
                controller.listHeader = {
                    AnyView(Color.clear.frame(height: chrome.headerHeight).accessibilityIdentifier("lab.tiles"))
                }
            }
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

        /// Lets layout passes and display frames run, until the list rests at its newest end (the
        /// slide on its spring takes about 0.35 s) when `atTop`.
        func settle(atTop: Bool = false) {
            var resting = 0
            for pass in 0 ..< 150 {
                list.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                guard pass >= 8 else { continue }
                guard atTop else { return }
                resting = abs(fromTop) < 0.5 ? resting + 1 : 0
                if resting >= 5 { return }
            }
        }

        func measure() {
            worst = 0
            worstDetail = ""
            samples = 0
        }

        /// How far the list is from its newest end (0: the newest rows are right under its top edge).
        var fromTop: CGFloat { list.contentOffset.y + list.adjustedContentInset.top }

        /// A row arrives at the top, as a Chief that posts does on Home.
        func arrive(_ id: Int) {
            rows.insert(Row(id: id), at: 0)
            controller.update(items: rows, edge: .end)
        }

        func headerHeight() -> CGFloat? {
            list.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))?.frame.height
        }
    }

    /// Home's header (about 480 pt, its tiles growing or shrinking by a preview bubble) changes height
    /// while the reader rests at the top following the newest rows and rows arrive: no frame moves a
    /// row being read without the list's own slide, and the list ends at its new top with the header
    /// at its new height. On base the rows under the header jumped by each change (it started at the
    /// reader's top edge, so no correction kept them).
    @Test func aHeaderResizingAtTheNewestEndSlidesLikeArrivals() throws {
        let host = Host(header: true)
        defer { host.window.isHidden = true }
        #expect(abs(host.fromTop) < 0.5, "the list starts at its newest end (\(host.fromTop) pt from it)")
        #expect(host.controller.followsNewest)
        host.measure()
        // Each step's header as laid out, whether its cell showed, and the list's distance from its top.
        var history: [String] = []
        func note(_ what: String) {
            let shown = host.list.cellForItem(at: IndexPath(item: 0, section: 0)) != nil
            history.append("\(what): want \(Int(host.chrome.headerHeight)) laid \(host.headerHeight().map { "\(Int($0))" } ?? "nil") cell \(shown) top \(Int(host.fromTop))")
        }
        for step in 0 ..< 8 {
            host.chrome.headerHeight += step.isMultiple(of: 2) ? 60 : -60
            host.controller.redrawChrome()
            host.settle(atTop: true)
            note("step \(step)")
            if step.isMultiple(of: 3) {
                host.arrive(1000 + step)
                host.settle(atTop: true)
                note("arrive \(step)")
            }
        }
        host.settle(atTop: true)
        note("end")
        #expect(host.samples > 8, "the measure judged \(host.samples) intervals")
        #expect(abs(host.worst) <= 0.5, "a row being read moved \(host.worst) pt: \(host.worstDetail)")
        #expect(abs(host.fromTop) < 0.5, "the list ended \(host.fromTop) pt from its new top")
        let header = try #require(host.headerHeight())
        #expect(abs(header - host.chrome.headerHeight) < 0.5,
                "the header is \(header) pt, not its \(host.chrome.headerHeight): \(history.joined(separator: "; "))")
        #expect(host.controller.followsNewest, "the list still follows its newest rows")
    }

    /// A drawer or a banner that opens over the top of a list read at its newest end (the top inset
    /// grows): the newest rows go down with the edge, nothing covers them. The search's tuck (the list
    /// scrolled by the drawer's height, then the drawer collapses by as much, as `PullDownSearch` does
    /// on launch): the rows go up with the edge and no further. On base the tuck measured as a shift of
    /// the drawer's height (`n+54`).
    @Test func theNewestRowsRideTheTopEdge() {
        let host = Host(header: false)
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

    /// Home's case as it happened (fleet step f2090f9e, `trail=n+60.0 insetTop=0.0`): the list keeps
    /// the screen's safe area, so the navigation bar's search drawer collapsing moves the list's frame
    /// up (and makes it taller) while the search's tuck scrolls it by the drawer's height in the same
    /// turn. The newest rows ride the frame's top edge: they end right under it, and no frame moves them
    /// beyond the edge's own move. On base the rows went up twice the drawer's height.
    @Test func theNewestRowsRideAFrameThatMoves() {
        let host = Host(header: false)
        defer { host.window.isHidden = true }
        let holder = host.list
        holder.frame = CGRect(x: 0, y: 116 + 60, width: 402, height: 874 - 116 - 60)
        host.settle()
        #expect(abs(host.fromTop) < 0.5)
        host.measure()
        // The tuck and the drawer's collapse, in one turn.
        host.list.contentOffset.y += 60
        holder.frame = CGRect(x: 0, y: 116, width: 402, height: 874 - 116)
        host.settle()
        #expect(abs(host.fromTop) < 0.5, "the newest rows are \(host.fromTop) pt from the top edge after the drawer collapsed")
        #expect(abs(host.worst) <= 0.5, "a row being read moved \(host.worst) pt as the drawer collapsed: \(host.worstDetail)")
        #expect(host.controller.followsNewest)
    }

    /// The list's frame moving under a finger (the bar's drawer collapsing as the person drags) moves
    /// its rows by exactly that much: the measure explains the frame's move and reads no shift.
    @Test func aFrameMoveUnderAFingerIsNoShift() {
        let host = Host(header: false)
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
        let host = Host(header: false)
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
        let host = Host(header: false)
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

    /// Home's top as the stress run met it (fleet step 713b47ed, `r+71,c+71,c+60`): a navigation bar
    /// with a search drawer that collapses as the list scrolls under it, the list its content scroll
    /// view with the drawer open at the top, a ~480 pt header whose tiles grow and shrink by 60 pt,
    /// and rows arriving that slide in. Holding the rows as a row lands is an offset move into the
    /// content; the bar answers it inside the same set by collapsing the drawer and moving the offset
    /// by its height. No frame may move a row being read without the list's own slide.
    @Test func aSearchDrawerAnsweringTheSlideMovesNoRow() {
        let controller = PagedListController<Row, RowView>(direction: .down, row: { RowView(row: $0) },
                                                           edgeView: { _, _ in AnyView(EmptyView()) })
        let chrome = Chrome()
        controller.listHeader = { AnyView(Color.clear.frame(height: chrome.headerHeight)) }
        let probe = PagedListProbe()
        var worst: CGFloat = 0
        var worstDetail = ""
        var samples = 0
        probe.frameShift = { shift in
            samples += 1
            if abs(shift) > abs(worst) { worst = shift }
        }
        probe.shiftDetail = { shift, detail in if abs(shift) >= abs(worst) { worstDetail = detail } }
        controller.probe = probe
        let screen = UIViewController()
        screen.title = "Home"
        screen.navigationItem.largeTitleDisplayMode = .never
        let search = UISearchController(searchResultsController: nil)
        screen.navigationItem.searchController = search
        screen.navigationItem.hidesSearchBarWhenScrolling = true
        let list = controller.collectionView
        list.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(list)
        screen.setContentScrollView(list, for: .top)
        let navigation = UINavigationController(rootViewController: screen)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        var rows = (0 ..< 100).map { Row(id: $0) }
        controller.update(items: rows, edge: .end)
        func frames(_ count: Int) {
            for _ in 0 ..< count {
                window.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
            }
        }
        frames(20)
        worst = 0
        worstDetail = ""
        samples = 0
        // About 10 arrivals a second for 3 s, the header toggling every 0.5 s.
        for step in 0 ..< 30 {
            if step.isMultiple(of: 5) {
                chrome.headerHeight += (step / 5).isMultiple(of: 2) ? 60 : -60
                controller.redrawChrome()
            }
            rows.insert(Row(id: 1000 + step), at: 0)
            controller.update(items: rows, edge: .end)
            frames(6)
        }
        frames(40)
        #expect(samples > 30, "the measure judged \(samples) intervals")
        #expect(abs(worst) <= 0.5, "a row being read moved \(worst) pt: \(worstDetail)")
        #expect(controller.followsNewest, "the list still follows its newest rows")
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
        var found: PagedListCollectionView?
        for _ in 0 ..< 60 {
            try? await Task.sleep(for: .milliseconds(16))
            window.layoutIfNeeded()
            CATransaction.flush()
            found = Self.list(in: host.view)
            if let found, found.numberOfSections > 0 { break }
        }
        let collection = try #require(found, "the PagedList draws its collection view")
        let navigationBar = try #require(Self.navigationBar(in: window), "the screen has a navigation bar")
        let bar = navigationBar.convert(navigationBar.bounds, to: nil).maxY
        #expect(bar > 40, "the navigation bar ends at \(bar) pt")
        // The first row shows right under the bar (and the banner).
        let first = try #require(collection.layoutAttributesForItem(at: IndexPath(item: 0, section: 0)))
        let firstTop = collection.convert(first.frame.origin, to: nil).y
        #expect(abs(firstTop - (bar + bannerHeight)) <= 0.5, "the first row's top is at \(firstTop), the bar and banner end at \(bar + bannerHeight)")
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
