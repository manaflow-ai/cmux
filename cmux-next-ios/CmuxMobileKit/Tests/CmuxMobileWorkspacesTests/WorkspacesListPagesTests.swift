#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Workspaces list shows its workspaces a page at a time (`WorkspacesListPages`): 100, and 100
/// more each time the list nears its end. A page counts workspaces, the ones inside a collapsed
/// group too. With every workspace in the list, a change to which rows exist cost about 80 ms at
/// 2,000 rows on an iPhone 16 Plus (2026-12-04).
@MainActor
@Suite struct WorkspacesListPagesTests {
    private func workspaces(_ count: Int, _ prefix: String = "w") -> [Workspace] {
        (0..<count).map { Workspace(id: "\(prefix)\($0)", macID: "mac-1", title: "\(prefix)\($0)", directory: "~", tabs: [], lastActivityAt: Date()) }
    }

    // MARK: What a page counts

    @Test func aPageIsAHundredWorkspacesAndTheRestAreLeftOut() {
        var pages = WorkspacesListPages(limit: WorkspacesListPages.size)
        #expect(pages.opens(250))
        #expect(pages.take(workspaces(250)).count == 100)
        #expect(pages.cut)
        // Nothing shows after the cut, not even a header with no rows: the list ends there.
        #expect(!pages.opens(0))
        #expect(pages.take(workspaces(3)).isEmpty)
    }

    @Test func aCollapsedGroupCountsEveryWorkspaceInItThoughNoneDraws() {
        var pages = WorkspacesListPages(limit: WorkspacesListPages.size)
        #expect(pages.take(workspaces(30)).count == 30)
        // A collapsed group of 60: its header alone draws, and 60 of the page are spent.
        #expect(pages.opens(60))
        pages.count(60)
        #expect(pages.left == 10)
        #expect(!pages.cut)
        #expect(pages.take(workspaces(40)).count == 10)
        #expect(pages.cut)
    }

    @Test func aCollapsedGroupLargerThanThePageEndsItWithoutACut() {
        var pages = WorkspacesListPages(limit: WorkspacesListPages.size)
        #expect(pages.opens(180))
        pages.count(180)
        // Its header showed all of it; the next workspace is the one left out.
        #expect(pages.left == 0)
        #expect(!pages.cut)
        // A group with no workspace costs nothing and still shows, then a run with rows does not.
        #expect(pages.opens(0))
        #expect(!pages.opens(5))
        #expect(pages.cut)
    }

    @Test func aRunStartsOnlyWhereThereIsRoomForItsFirstRow() {
        var pages = WorkspacesListPages(limit: WorkspacesListPages.size)
        #expect(pages.take(workspaces(100)).count == 100)
        // The page is full and nothing was left out yet: a header never draws over no rows.
        #expect(!pages.cut)
        #expect(!pages.opens(12))
        #expect(pages.cut)
    }

    @Test func noLimitShowsEveryWorkspace() {
        var pages = WorkspacesListPages(limit: nil)
        #expect(pages.opens(12_000))
        #expect(pages.take(workspaces(12_000)).count == 12_000)
        #expect(!pages.cut)
    }

    @Test func revealingAWorkspaceShowsThePagesThroughIt() {
        let runs = [workspaces(3, "n"), workspaces(0), workspaces(150, "a"), workspaces(200, "b")]
        #expect(WorkspacesListPages.limit(toShow: "n2", in: runs) == 100)
        #expect(WorkspacesListPages.limit(toShow: "a96", in: runs) == 100)
        #expect(WorkspacesListPages.limit(toShow: "a97", in: runs) == 200)
        #expect(WorkspacesListPages.limit(toShow: "b199", in: runs) == 400)
        #expect(WorkspacesListPages.limit(toShow: "gone", in: runs) == nil)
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
        var limits: [Int] = []
    }

    private func host() -> Host {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        let list = WorkspacesListController(control: WorkspacesListControl())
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
            page: { asked.limits.append($0) }
        )
        return Host(window: window, list: list, view: view, actions: actions, asked: asked)
    }

    /// The list's model with `rows` rows, as its pages built it: asked for `limit` workspaces, and
    /// `more` when some were left out.
    private func show(_ host: Host, rows: Int, limit: Int?, more: Bool) {
        var model = WorkspacesApplyPerFrameTests.model(rows)
        model.pageLimit = limit
        model.hasMore = more
        host.list.update(model: model, actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.layoutIfNeeded()
        turn()
    }

    private func turn() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }

    @Test func aFullPageAtTheTopAsksForNothing() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, rows: 100, limit: 100, more: true)
        #expect(host.asked.limits.isEmpty)
    }

    @Test func nearTheEndTheListAsksForTheNextPageOnce() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, rows: 100, limit: 100, more: true)
        let end = host.view.contentSize.height - host.view.bounds.height
        host.view.contentOffset.y = end - host.view.bounds.height
        host.view.layoutIfNeeded()
        turn()
        #expect(host.asked.limits == [200])
        // The same model, scrolled further: it asked already.
        host.view.contentOffset.y = end
        host.view.layoutIfNeeded()
        turn()
        #expect(host.asked.limits == [200])
        // The next page came: the end is far again, and the page after is asked for only near it.
        show(host, rows: 200, limit: 200, more: true)
        #expect(host.asked.limits == [200])
    }

    @Test func aListWithNothingLeftOutAsksForNothingAtItsEnd() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, rows: 60, limit: 100, more: false)
        host.view.contentOffset.y = host.view.contentSize.height - host.view.bounds.height
        host.view.layoutIfNeeded()
        turn()
        #expect(host.asked.limits.isEmpty)
    }

    /// A page of collapsed groups draws a few headers: the list fills its screen by asking on, and
    /// never goes back under what filled it.
    @Test func aPageThatDoesNotFillTheScreenAsksOnFromTheTop() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, rows: 4, limit: 100, more: true)
        #expect(host.asked.limits == [200])
        show(host, rows: 8, limit: 200, more: true)
        #expect(host.asked.limits == [200, 300])
        show(host, rows: 150, limit: 300, more: true)
        // Filled, at rest at the top: 300 is what fills the screen here, so nothing is given back.
        host.list.askForPages(ended: true)
        turn()
        #expect(host.asked.limits == [200, 300])
    }

    @Test func atRestAtTheTopTheListGoesBackToItsFirstPage() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, rows: 100, limit: 100, more: true)
        host.view.contentOffset.y = host.view.contentSize.height - host.view.bounds.height
        host.view.layoutIfNeeded()
        turn()
        show(host, rows: 200, limit: 200, more: true)
        #expect(host.asked.limits == [200])
        // Back at the top, the scroll ended: the second page's rows, far under the screen, go.
        host.view.contentOffset.y = -host.view.adjustedContentInset.top
        host.list.scrollViewDidEndDecelerating(host.view)
        turn()
        #expect(host.asked.limits == [200, 100])
    }

    @Test func aListWithNoPagesNeverAsks() {
        let host = host()
        defer { host.window.isHidden = true }
        show(host, rows: 4, limit: nil, more: false)
        host.list.askForPages(ended: true)
        turn()
        #expect(host.asked.limits.isEmpty)
    }
}
#endif
