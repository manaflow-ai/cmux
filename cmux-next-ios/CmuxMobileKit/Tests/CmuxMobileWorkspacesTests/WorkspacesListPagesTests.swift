#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Workspaces list shows a window of its workspaces (`WorkspacesListPages`): a few pages of 100
/// around what is on screen. A page counts workspaces, the ones inside a collapsed group too. The
/// next page comes in near the window's end, the page before near its start, and a page far from
/// the screen goes: with every workspace in the list, a change to which rows exist cost about
/// 80 ms at 2,000 rows on an iPhone 16 Plus (2026-12-04).
@MainActor
@Suite(.serialized) struct WorkspacesListPagesTests {
    private func workspaces(_ count: Int, _ prefix: String = "w") -> [Workspace] {
        (0..<count).map { Workspace(id: "\(prefix)\($0)", macID: "mac-1", title: "\(prefix)\($0)", directory: "~", tabs: [], lastActivityAt: Date()) }
    }

    // MARK: What a page counts

    /// The calls change the pages, so each is made outside its `#expect`.
    private func header(_ pages: inout WorkspacesListPages, _ count: Int) -> Bool { pages.header(count) }
    private func collapsed(_ pages: inout WorkspacesListPages, _ count: Int) -> Bool { pages.collapsed(count) }
    private func taken(_ pages: inout WorkspacesListPages, _ count: Int) -> [String] { pages.take(workspaces(count)).map(\.id) }

    @Test func aPageIsAHundredWorkspacesAndTheRestAreLeftOut() {
        var pages = WorkspacesListPages(limit: WorkspacesListPages.size)
        let (titled, shown) = (header(&pages, 250), taken(&pages, 250))
        #expect(titled)
        #expect(shown.count == 100)
        #expect(pages.cut)
        // Nothing shows after the cut, not even a header with no rows: the list ends there.
        let (after, rows) = (header(&pages, 0), taken(&pages, 3))
        #expect(!after)
        #expect(rows.isEmpty)
    }

    @Test func aWindowFurtherDownPassesOverTheWorkspacesBeforeIt() {
        var pages = WorkspacesListPages(window: 200..<400)
        // A run of 30 before the window: no header, no rows.
        let (early, none) = (header(&pages, 30), taken(&pages, 30))
        #expect(!early)
        #expect(none.isEmpty)
        // A run of 500 that started before the window: its rows 170 to 369 show, without the
        // header (the page its first row is on holds it), and the workspace after them is left out.
        let (inside, shown) = (header(&pages, 500), taken(&pages, 500))
        #expect(!inside)
        #expect(shown.first == "w170")
        #expect(shown.last == "w369")
        #expect(shown.count == 200)
        #expect(pages.cut)
    }

    @Test func aRunThatStartsInsideTheWindowShowsItsHeader() {
        var pages = WorkspacesListPages(window: 100..<300)
        let before = taken(&pages, 100)
        #expect(before.isEmpty)
        // The next run starts at the window's first place: header and rows.
        let (titled, shown) = (header(&pages, 40), taken(&pages, 40))
        #expect(titled)
        #expect(shown.count == 40)
        #expect(!pages.cut)
    }

    @Test func aCollapsedGroupCountsEveryWorkspaceInItThoughNoneDraws() {
        var pages = WorkspacesListPages(limit: WorkspacesListPages.size)
        let first = taken(&pages, 30)
        #expect(first.count == 30)
        // A collapsed group of 60: its header alone draws, and 60 of the page are spent.
        let group = collapsed(&pages, 60)
        #expect(group)
        #expect(pages.left == 10)
        #expect(!pages.cut)
        let rest = taken(&pages, 40)
        #expect(rest.count == 10)
        #expect(pages.cut)
    }

    @Test func aCollapsedGroupLargerThanThePageEndsItWithoutACut() {
        var pages = WorkspacesListPages(limit: WorkspacesListPages.size)
        let group = collapsed(&pages, 180)
        #expect(group)
        // Its header showed all of it; the next workspace is the one left out.
        #expect(pages.left == 0)
        #expect(!pages.cut)
        // A group with no workspace costs nothing and still shows, then a run with rows does not.
        let (empty, next) = (collapsed(&pages, 0), header(&pages, 5))
        #expect(empty)
        #expect(!next)
        #expect(pages.cut)
    }

    /// A window wholly inside a long collapsed group still draws something: the group's header.
    @Test func aCollapsedGroupDrawsWhereverItReachesIntoTheWindow() {
        var inside = WorkspacesListPages(window: 300..<600)
        let rows = taken(&inside, 50)
        let within = collapsed(&inside, 1000)
        #expect(rows.isEmpty)
        #expect(within)
        #expect(inside.left == 0)
        // And not where it ends before the window.
        var after = WorkspacesListPages(window: 300..<600)
        let earlier = collapsed(&after, 200)
        #expect(!earlier)
        #expect(after.skip == 100)
        #expect(after.left == 300)
    }

    @Test func aRunStartsOnlyWhereThereIsRoomForItsFirstRow() {
        var pages = WorkspacesListPages(limit: WorkspacesListPages.size)
        let shown = taken(&pages, 100)
        #expect(shown.count == 100)
        // The page is full and nothing was left out yet: a header never draws over no rows.
        #expect(!pages.cut)
        let next = header(&pages, 12)
        #expect(!next)
        #expect(pages.cut)
    }

    @Test func noWindowShowsEveryWorkspace() {
        var pages = WorkspacesListPages(window: nil)
        let (titled, shown) = (header(&pages, 12_000), taken(&pages, 12_000))
        #expect(titled)
        #expect(shown.count == 12_000)
        #expect(!pages.cut)
        #expect(pages.breaks.isEmpty)
    }

    @Test func eachLaterPageInTheWindowIsMarkedByItsFirstRow() {
        var pages = WorkspacesListPages(window: 100..<400)
        // Rows at places 100 to 399, told in order; a collapsed group hides places 195 to 204.
        for place in 100..<400 where !(195..<205).contains(place) { pages.mark("r\(place)", at: place) }
        // Page 2 starts inside the group: its first row is the first one after it.
        #expect(pages.breaks == ["r205", "r300"])
    }

    @Test func thePageOfAWorkspaceAndTheWindowAsItMoves() {
        let runs = [workspaces(3, "n"), workspaces(0), workspaces(150, "a"), workspaces(200, "b")]
        #expect(WorkspacesListPages.page(of: "n2", in: runs) == 0)
        #expect(WorkspacesListPages.page(of: "a96", in: runs) == 0)
        #expect(WorkspacesListPages.page(of: "a97", in: runs) == 1)
        #expect(WorkspacesListPages.page(of: "b199", in: runs) == 3)
        #expect(WorkspacesListPages.page(of: "gone", in: runs) == nil)
        #expect(WorkspacesListPages.moved(0..<1, start: 0, end: 1) == 0..<2)
        #expect(WorkspacesListPages.moved(0..<3, start: 1, end: 1) == 1..<4)
        #expect(WorkspacesListPages.moved(0..<1, start: -1, end: -1) == 0..<1)
        #expect(WorkspacesListPages.moved(4..<6, start: 1, end: -1) == 5..<6)
    }

    // MARK: When the list asks

    private struct Host {
        let window: UIWindow
        let list: WorkspacesListController
        let view: WorkspacesCollectionView
        let actions: WorkspacesCollectionActions
        let asked: Asked
    }

    private final class Asked {
        var pages: [Range<Int>] = []
    }

    private func host() -> Host {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        let list = WorkspacesListController(control: WorkspacesListControl())
        // The list as it was before live structure became the default (`WorkspacesLiveStructure`, the
        // `off` switch): these pin its rules (reorders held while the list moves, animated at rest).
        list.liveStructureOverride = false
        let view = list.makeView()
        let screen = UIViewController()
        view.frame = screen.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = screen
        window.makeKeyAndVisible()
        let asked = Asked()
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil,
            page: { asked.pages.append($0) }
        )
        return Host(window: window, list: list, view: view, actions: actions, asked: asked)
    }

    /// The list's model as its pages built it: the rows at `places` (w0, w1, ...), the window of
    /// `pages`, `more` when workspaces after them were left out, and each later page's first row.
    private func show(_ host: Host, places: Range<Int>, pages: Range<Int>?, more: Bool) {
        var model = WorkspacesListModel()
        let ids = places.map { WorkspacesListModel.rowID("w\($0)") }
        model.sections = [ListSectionIDs(id: "recent", items: ids)]
        for (id, place) in zip(ids, places) { model.items[id] = WorkspacesApplyPerFrameTests.row(place) }
        model.pageWindow = pages
        model.hasMore = more
        if let pages {
            model.pageBreaks = pages.dropFirst().map { WorkspacesListModel.rowID("w\($0 * WorkspacesListPages.size)") }.filter { model.items[$0] != nil }
        }
        host.list.update(model: model, actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.layoutIfNeeded()
        turn()
    }

    private func turn() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }

    /// Scrolls so `screens` screens of rows are left under the visible area.
    private func scroll(_ host: Host, toLeaveBelow screens: CGFloat) {
        host.view.contentOffset.y = host.view.contentSize.height - host.view.bounds.height * (1 + screens)
        host.view.layoutIfNeeded()
        turn()
    }

    /// Where row `place` is on screen (its top against the list's offset).
    private func onScreen(_ host: Host, _ place: Int) -> CGFloat? {
        guard let source = host.view.dataSource as? UICollectionViewDiffableDataSource<String, String>,
              let path = source.indexPath(for: WorkspacesListModel.rowID("w\(place)")),
              let frame = host.view.layoutAttributesForItem(at: path)?.frame else { return nil }
        return frame.minY - host.view.contentOffset.y
    }

    @Test func aFullPageAtTheTopAsksForNothing() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, places: 0..<100, pages: 0..<1, more: true)
        #expect(host.asked.pages.isEmpty)
    }

    @Test func nearTheEndTheListAsksForTheNextPageOnce() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, places: 0..<100, pages: 0..<1, more: true)
        scroll(host, toLeaveBelow: 1)
        #expect(host.asked.pages == [0..<2])
        // The same model, scrolled further: it asked already.
        scroll(host, toLeaveBelow: 0)
        #expect(host.asked.pages == [0..<2])
    }

    @Test func aListWithNothingLeftOutAsksForNothingAtItsEnd() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, places: 0..<60, pages: 0..<1, more: false)
        scroll(host, toLeaveBelow: 0)
        #expect(host.asked.pages.isEmpty)
    }

    /// A page of collapsed groups draws a few headers: the list fills its screen by asking on.
    @Test func aPageThatDoesNotFillTheScreenAsksOnFromTheTop() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, places: 0..<4, pages: 0..<1, more: true)
        #expect(host.asked.pages == [0..<2])
        show(host, places: 0..<8, pages: 0..<2, more: true)
        #expect(host.asked.pages == [0..<2, 0..<3])
    }

    /// The finger lifts from the list with `velocity` (points a millisecond, down the list
    /// positive), on a clock that stands still: the coast keeps all of its travel.
    private func fling(_ host: Host, velocity: CGFloat) {
        host.list.coastClock = { 100 }
        var target = host.view.contentOffset
        host.list.scrollViewWillEndDragging(host.view, withVelocity: CGPoint(x: 0, y: velocity), targetContentOffset: &target)
        turn()
    }

    @Test func aFlingThatWillReachTheWindowsEndBringsTheNextPageAsTheFingerLifts() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, places: 0..<100, pages: 0..<1, more: true)
        // Far from the window's end: at rest here the list asks for nothing.
        scroll(host, toLeaveBelow: 5)
        #expect(host.asked.pages == [])
        // A slow flick ends well short of it.
        fling(host, velocity: 0.5)
        #expect(host.list.coastTravel() < host.view.bounds.height)
        #expect(host.asked.pages == [])
        // A fast one lands near it: the page comes now, not as the list slows at the end.
        fling(host, velocity: 8)
        #expect(host.list.coastTravel() > host.view.bounds.height * 3)
        #expect(host.asked.pages == [0..<2])
    }

    @Test func aFlingUpTowardTheWindowsStartBringsThePageBefore() {
        let host = host()
        defer { host.window.isHidden = true }
        // The rows first, with no window: a list shown at the top of a window that starts further down
        // asks for the page before at once (`scrollingUpTheWindowSlidesUp`), and only once a window.
        show(host, places: 100..<300, pages: nil, more: true)
        // Two screens above the window's second page: nothing to ask for at rest.
        let second = (onScreen(host, 200) ?? 0) + host.view.contentOffset.y
        host.view.contentOffset.y = second - host.view.bounds.height * 2
        host.view.layoutIfNeeded()
        turn()
        show(host, places: 100..<300, pages: 1..<3, more: true)
        #expect(host.asked.pages == [])
        // Flung up far enough to reach the window's start, whatever a row's height.
        let screens = host.view.contentOffset.y / host.view.bounds.height
        fling(host, velocity: -screens * host.view.bounds.height / 499)
        #expect(host.asked.pages == [0..<3])
    }

    @Test func aPageOnAFlingsWayIsNotGivenUp() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, places: 0..<100, pages: 0..<1, more: false)
        // Flung down by four pages' rows.
        fling(host, velocity: host.view.contentSize.height * 4 / 499)
        #expect(host.asked.pages == [])
        // Four pages, the last far below the screen: at rest it would go (`aWindowPastThePagesItKeepsGivesUpItsFarPage`).
        show(host, places: 0..<400, pages: 0..<4, more: false)
        #expect(host.asked.pages == [])
    }

    @Test func aCoastSpendsItselfInSeconds() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, places: 0..<100, pages: 0..<1, more: false)
        fling(host, velocity: 8)
        #expect(host.list.coastTravel(now: 100) > 1000)
        #expect(host.list.coastTravel(now: 105) < 1)
        // A finger back on the list ends it at once.
        host.list.scrollViewWillBeginDragging(host.view)
        #expect(host.list.coastTravel(now: 100) == 0)
    }

    /// A page far below the screen stays while the window is small: it is there for the scroll
    /// back down, and giving it up alone was an apply of its own for every page scrolled.
    @Test func aPageFarBelowTheScreenStaysInASmallWindow() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, places: 0..<200, pages: 0..<2, more: true)
        #expect(host.asked.pages == [])
        show(host, places: 0..<300, pages: 0..<3, more: true)
        #expect(host.asked.pages == [])
    }

    /// Past the pages it keeps, the window gives up its far page by itself.
    @Test func aWindowPastThePagesItKeepsGivesUpItsFarPage() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, places: 0..<400, pages: 0..<4, more: true)
        #expect(host.asked.pages == [0..<3])
    }

    /// Deep in the list: the next page comes in and the first one, wholly far above, goes in the
    /// same ask, so the list never holds more than the pages around the screen.
    @Test func scrollingDownTheWindowSlidesDown() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, places: 0..<100, pages: 0..<1, more: true)
        scroll(host, toLeaveBelow: 1)
        #expect(host.asked.pages == [0..<2])
        // The second page came in under the screen: nothing more to ask where the list is.
        show(host, places: 0..<200, pages: 0..<2, more: true)
        #expect(host.asked.pages == [0..<2])
        scroll(host, toLeaveBelow: 1)
        #expect(host.asked.pages == [0..<2, 1..<3])
    }

    /// Scrolled back up to the start of a window further down: the page before comes in, and the
    /// last one, far below, goes.
    @Test func scrollingUpTheWindowSlidesUp() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, places: 200..<400, pages: 2..<4, more: true)
        #expect(host.asked.pages == [1..<3])
    }

    /// The page before comes in above the rows on screen, at the top of a window further down:
    /// the row being read stays where it is.
    @Test func aPageComingInAboveKeepsTheRowsOnScreenInPlace() throws {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, places: 100..<200, pages: 1..<2, more: true)
        let before = try #require(onScreen(host, 100))
        show(host, places: 0..<200, pages: 0..<2, more: true)
        let after = try #require(onScreen(host, 100))
        #expect(abs(after - before) <= 0.5)
        #expect(host.view.contentOffset.y > host.view.bounds.height)
    }

    /// A page going above the rows on screen leaves the row being read where it is.
    @Test func aPageGoingAboveKeepsTheRowsOnScreenInPlace() throws {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, places: 0..<200, pages: 0..<2, more: true)
        scroll(host, toLeaveBelow: 2.5)
        let source = try #require(host.view.dataSource as? UICollectionViewDiffableDataSource<String, String>)
        let top = host.view.contentOffset.y + host.view.adjustedContentInset.top
        let reader = try #require(host.view.indexPathsForVisibleItems.sorted().first { path in
            (host.view.layoutAttributesForItem(at: path)?.frame.midY ?? 0) > top
        }.flatMap { source.itemIdentifier(for: $0) })
        let place = try #require(Int(reader.dropFirst("ws.w".count)))
        #expect(place > 100)
        let before = try #require(onScreen(host, place))
        show(host, places: 100..<200, pages: 1..<2, more: true)
        let after = try #require(onScreen(host, place))
        #expect(abs(after - before) <= 0.5)
    }

    /// A tap on the status bar, pages below the top: the first page comes back, and the list
    /// scrolls up to its top from two screens below it, not by a cut (a recording of 2026-12-04).
    @Test func aTapOnTheStatusBarScrollsToTheTopOfTheFirstPage() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, places: 300..<500, pages: 3..<5, more: true)
        scroll(host, toLeaveBelow: 2.5)
        let asked = host.asked.pages.count
        #expect(!host.list.scrollViewShouldScrollToTop(host.view), "the list's own way to the top, not UIKit's through four pages it does not hold")
        #expect(host.asked.pages.count == asked + 1)
        #expect(host.asked.pages.last == 0..<1)
        let top = -host.view.adjustedContentInset.top
        host.list.update(model: firstPage(), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        #expect(host.list.topJumpCount == 1)
        #expect(host.list.animatedTopJumpCount == 1)
        // The rows that were on screen fade out over the first page's: the swap is never a cut
        // (the volatility bench's to-top: 9 rows popped and 10 vanished in one frame, 2026-12-16).
        #expect(host.list.topCovers == 1)
        // On its way: no further from the top than the lead it started with, and a row. Laid out at the lead,
        // the rows there are measured (the list's 44 pt estimate becomes their height) and UIKit keeps them in
        // place by moving the offset: 9.33 pt on the fleet's iPhone 17 Pro (T54). `restore` notes the same
        // estimate-to-height move for a row under a finger.
        #expect(host.view.contentOffset.y <= top + host.view.bounds.height * WorkspacesListController.topLead + 44)
        // The kit's unit host runs no scroll animation (FeedMemoryCapListTests `jump`: an animated
        // `setContentOffset` never moved and never ended there), so the scroll's last frame and its end are
        // played as UIKit reports them. What is checked from here: the list stays at its top once the scroll
        // ends, asks for nothing more, and lost no page (the scroll's own frames are the stress bench's).
        host.view.contentOffset.y = top
        host.view.layoutIfNeeded()
        host.list.scrollViewDidEndScrollingAnimation(host.view)
        turn()
        #expect(abs(host.view.contentOffset.y - top) <= 0.5)
        #expect(host.asked.pages.count == asked + 1)
        #expect(host.list.pageLostCount == 0)
    }

    /// The first page alone, as the owner builds it after the tap.
    private func firstPage() -> WorkspacesListModel {
        var model = WorkspacesListModel()
        let ids = (0..<100).map { WorkspacesListModel.rowID("w\($0)") }
        model.sections = [ListSectionIDs(id: "recent", items: ids)]
        for (id, place) in zip(ids, 0..<100) { model.items[id] = WorkspacesApplyPerFrameTests.row(place) }
        model.pageWindow = 0..<1
        model.hasMore = true
        return model
    }

    /// Pages coming and going above and below the screen leave the rows on screen where they
    /// are, by the list's own check after each (`pageShiftCount`).
    @Test func noChangeOfPagesMovesTheRowsOnScreen() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, places: 200..<400, pages: 2..<4, more: true)
        scroll(host, toLeaveBelow: 1.5)
        // The first list's window is a change of pages too (none to 2..<4): the four below are counted from here.
        let applied = host.list.pageApplyCount
        #expect(applied == 1, "the first list's window, and nothing during the scroll")
        show(host, places: 100..<400, pages: 1..<4, more: true)
        show(host, places: 100..<500, pages: 1..<5, more: true)
        show(host, places: 200..<500, pages: 2..<5, more: true)
        show(host, places: 200..<400, pages: 2..<4, more: true)
        #expect(host.list.pageApplyCount == applied + 4)
        #expect(host.list.pageShiftCount == 0)
        #expect(host.list.pageLostCount == 0)
    }

    /// A page that came in above is laid out before the row being read is put back: the list
    /// then stood at the old offset, at the top of the new window, and asked for the page before
    /// that one and gave up the page it was reading (a recording of 2026-12-04: the list went
    /// blank and came to rest at its last rows). It asks from where the reader is.
    @Test func aPageThatCameInAboveIsNotReadFromTheOldOffset() throws {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, places: 200..<300, pages: 2..<3, more: true)
        #expect(host.asked.pages == [1..<3])
        let before = try #require(onScreen(host, 200))
        show(host, places: 100..<300, pages: 1..<3, more: true)
        // A page below the window's start, with a page under the screen: nothing to ask for.
        #expect(host.asked.pages == [1..<3])
        let after = try #require(onScreen(host, 200))
        #expect(abs(after - before) <= 0.5)
        #expect(host.list.pageLostCount == 0)
        #expect(host.list.pageRecoverCount == 0)
    }

    /// The same going down: the first page went, and at the old offset the new rows ended under
    /// the screen, so the list asked for the next page at once and gave it back a moment later
    /// (two applies more for each page scrolled, on a simulator).
    @Test func aPageThatWentAboveIsNotReadFromTheOldOffset() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, places: 0..<100, pages: 0..<1, more: true)
        scroll(host, toLeaveBelow: 1)
        show(host, places: 0..<200, pages: 0..<2, more: true)
        scroll(host, toLeaveBelow: 1)
        #expect(host.asked.pages == [0..<2, 1..<3])
        show(host, places: 100..<300, pages: 1..<3, more: true)
        #expect(host.asked.pages == [0..<2, 1..<3])
        #expect(host.list.pageAskCount == 2)
    }

    /// Past the end of its rows with none on screen, the list has no row to keep in place, and
    /// every page from there looked like the window's end: it comes back to its last rows and
    /// asks from there.
    @Test func aListPastItsLastRowComesBackToThem() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, places: 100..<300, pages: 1..<3, more: true)
        let asked = host.asked.pages
        host.view.contentOffset.y = host.view.contentSize.height + host.view.bounds.height * 3
        host.view.layoutIfNeeded()
        turn()
        #expect(host.list.pageRecoverCount == 1)
        #expect(host.view.contentOffset.y <= host.view.contentSize.height - host.view.bounds.height + host.view.adjustedContentInset.bottom + 0.5)
        #expect(host.asked.pages.count <= asked.count + 1)
        #expect(!host.view.indexPathsForVisibleItems.isEmpty)
    }

    /// A list that moves fast with no fling to read (a scroll from code, a fling UIKit sped up)
    /// asks for the page ahead of where its speed takes it, not when it is two screens away.
    @Test func aListMovingFastAsksAheadOfItsSpeed() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, places: 0..<100, pages: 0..<1, more: true)
        // Later than any step the list has seen on the real clock.
        var now: CFTimeInterval = CACurrentMediaTime() + 10
        host.list.coastClock = { now }
        // Six screens from the window's end: at rest, and at a reader's pace, nothing to ask for.
        let from = host.view.contentSize.height - host.view.bounds.height * 7
        for step in 0..<4 {
            now += 1.0 / 60
            host.view.contentOffset.y = from + CGFloat(step) * 10
            host.view.layoutIfNeeded()
        }
        turn()
        #expect(host.asked.pages == [])
        // 12,000 pt/s: the next third of a second passes the window's end.
        for step in 0..<3 {
            now += 1.0 / 60
            host.view.contentOffset.y = from + 30 + CGFloat(step + 1) * 200
            host.view.layoutIfNeeded()
        }
        turn()
        #expect(host.asked.pages == [0..<2])
    }

    /// A workspace that comes above the rows on screen, at rest mid-list, applies with no
    /// animation and leaves the row being read where it is: animated, the rows on screen jumped
    /// by up to a row and eased back.
    @Test func aRowComingAboveTheScreenAtRestIsNotAnimated() throws {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, places: 0..<100, pages: 0..<1, more: false)
        scroll(host, toLeaveBelow: 3)
        let source = try #require(host.view.dataSource as? UICollectionViewDiffableDataSource<String, String>)
        let top = host.view.contentOffset.y + host.view.adjustedContentInset.top
        let reader = try #require(host.view.indexPathsForVisibleItems.sorted().first { path in
            (host.view.layoutAttributesForItem(at: path)?.frame.midY ?? 0) > top
        }.flatMap { source.itemIdentifier(for: $0) })
        let place = try #require(Int(reader.dropFirst("ws.w".count)))
        let before = try #require(onScreen(host, place))
        // The same rows with one more above them (w1000 at the top), animated as the owner asks
        // when a workspace comes.
        var model = WorkspacesListModel()
        let ids = ([1000] + Array(0..<100)).map { WorkspacesListModel.rowID("w\($0)") }
        model.sections = [ListSectionIDs(id: "recent", items: ids)]
        for (id, at) in zip(ids, [1000] + Array(0..<100)) { model.items[id] = WorkspacesApplyPerFrameTests.row(at) }
        model.pageWindow = 0..<1
        host.list.update(model: model, actions: host.actions, animated: true, membershipKey: 1)
        turn()
        host.view.layoutIfNeeded()
        #expect(host.list.unanimatedAboveReaderCount == 1)
        let after = try #require(onScreen(host, place))
        #expect(abs(after - before) <= 0.5)
        // Applied at once: no animation of the list's offset left running.
        #expect(host.view.layer.animationKeys()?.contains { $0.hasPrefix("bounds") } != true)
    }

    @Test func aListWithNoPagesNeverAsks() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, places: 0..<4, pages: nil, more: false)
        #expect(host.asked.pages.isEmpty)
    }
}
#endif
