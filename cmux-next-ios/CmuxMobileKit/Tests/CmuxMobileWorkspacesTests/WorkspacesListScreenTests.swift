#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Workspaces page on PagedList, hosted as the shell hosts it: what the old list's own
/// collection view did for its screen still holds (review of #73366).
@MainActor
@Suite(.serialized) struct WorkspacesListScreenTests {
    struct Page: View {
        let store: AppStore
        let creator: WorkspaceCreator
        var bottomRoom: CGFloat = 0

        var body: some View {
            NavigationStack {
                WorkspacesList(store: store, creator: creator, open: { _ in })
                    .navigationBarTitleDisplayMode(.inline)
            }
            .environment(\.cmuxMobileFloatingBottomRoom, bottomRoom)
        }
    }

    private func settle(_ seconds: TimeInterval = 0.6) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// Settles with the main actor free: a nested run loop inside this test's own main-actor job
    /// never runs other main-actor jobs, so the list's read-ahead (`Task { await model.loadMore() }`)
    /// and the reveal's window move would wait until the test ends. Sleeping lets them run, as they
    /// do in the app.
    private func idle(_ seconds: TimeInterval) async throws {
        try await Task.sleep(for: .seconds(seconds))
        settle(0.01)
    }

    private static func find(in view: UIView, _ match: (UIView) -> Bool) -> UIView? {
        if match(view) { return view }
        for sub in view.subviews { if let hit = find(in: sub, match) { return hit } }
        return nil
    }

    private func host(count: Int, bottomRoom: CGFloat = 0) throws -> (UIWindow, UICollectionView) {
        let (window, list, _) = try hostWithStore(count: count, bottomRoom: bottomRoom)
        return (window, list)
    }

    private func hostWithStore(count: Int, bottomRoom: CGFloat = 0) throws -> (UIWindow, UICollectionView, AppStore) {
        let store = AppStore.mock()
        let macID = try #require(store.activeWorkspaces.first).macID
        store.replaceWorkspaces(macID: macID, with: (0..<count).map {
            Workspace(id: "screen-w\($0)", macID: macID, title: "agent \($0)", directory: "~/p\($0)", branch: "main",
                      tabs: [], lastActivityAt: Date(timeIntervalSince1970: 1_000_000 - Double($0)))
        })
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: Page(store: store, creator: creator, bottomRoom: bottomRoom))
        window.makeKeyAndVisible()
        settle()
        let list = try #require(Self.find(in: window) { ($0 as? UICollectionView)?.accessibilityIdentifier == "workspaces.list" } as? UICollectionView,
                                "no Workspaces list in the page")
        return (window, list, store)
    }

    /// Whether workspace `id`'s row is on screen (each row carries a frame probe named by its id).
    private static func showsRow(_ id: String, in list: UICollectionView, window: UIWindow) -> Bool {
        list.layoutIfNeeded()
        let visible = list.convert(list.bounds.inset(by: list.adjustedContentInset), to: window)
        return find(in: list) { view in
            guard let probe = view as? FrameProbe.Probe, probe.window != nil, probe.id == id else { return false }
            return visible.intersects(probe.convert(probe.bounds, to: window))
        } != nil
    }

    /// The list rig's down pass (ListStressRig) stopped about 240 rows into a 2,000-row list on the
    /// fleet: a reader who keeps scrolling down a long list reaches its last row, page after page,
    /// with no more than the window in memory.
    @Test func scrollingDownReadsEveryPageToTheEnd() async throws {
        let (window, list, _) = try hostWithStore(count: 2000)
        defer { window.isHidden = true }
        func lastHeld() -> Int {
            let ids = ListRowsLookup.byIdentifier["workspaces.list"]?.ids() ?? []
            return ids.compactMap { id -> Int? in
                guard let r = id.range(of: "screen-w") else { return nil }
                return Int(id[r.upperBound...])
            }.max() ?? -1
        }
        var steps = 0
        while lastHeld() < 1999, steps < 1500 {
            let bottom = list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom
            list.setContentOffset(CGPoint(x: 0, y: min(list.contentOffset.y + 300, max(bottom, 0))), animated: false)
            try await idle(0.03)
            steps += 1
        }
        let held = ListRowsLookup.byIdentifier["workspaces.list"]?.ids().count ?? 0
        let state = ListRowsLookup.byIdentifier["workspaces.list"]?.state() ?? ""
        #expect(lastHeld() == 1999,
                "stopped at row \(lastHeld()) after \(steps) steps: offset \(Int(list.contentOffset.y)), content \(Int(list.contentSize.height)), rows held \(held); \(state)")
        #expect(held <= 200 + 2 * WorkspacesListSource.pageSize)
    }

    /// Review of #73366: Reveal Workspace in List of a row on a page not read yet, with the reader in
    /// the middle of a long list (the list's own reader report pulled the window back off the row).
    /// The row ends on screen.
    @Test func revealOfAFarRowWithTheReaderMidListShowsIt() async throws {
        let (window, list, store) = try hostWithStore(count: 3000)
        defer { window.isHidden = true }
        // Read down a few screens: pages load as the reader nears the end.
        for _ in 0..<12 {
            list.setContentOffset(CGPoint(x: 0, y: list.contentOffset.y + list.bounds.height), animated: false)
            try await idle(0.15)
        }
        #expect(list.contentOffset.y > list.bounds.height * 4)
        store.requestReveal("screen-w2500")
        try await idle(2.0)
        #expect(Self.showsRow("screen-w2500", in: list, window: window), "the revealed row is not on screen")
    }

    /// Parity with the old list (fleet shots 72a17d97 vs 4ddb998a, extra-small text): a list whose
    /// rows all fit opens at its top, with the Needs You title and the search drawer showing. On
    /// PagedList it opened scrolled past the title, the first row under the bar.
    @Test(arguments: [UIContentSizeCategory.extraSmall, .large, .accessibilityExtraExtraExtraLarge])
    func theListOpensAtItsTop(category: UIContentSizeCategory) async throws {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.traitOverrides.preferredContentSizeCategory = category
        window.rootViewController = UIHostingController(rootView: Page(store: store, creator: creator))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await idle(1.0)
        let list = try #require(Self.find(in: window) { ($0 as? UICollectionView)?.accessibilityIdentifier == "workspaces.list" } as? UICollectionView)
        list.layoutIfNeeded()
        let top = -list.adjustedContentInset.top
        #expect(abs(list.contentOffset.y - top) <= 1,
                "opened at \(list.contentOffset.y), top is \(top) (content \(list.contentSize.height), bounds \(list.bounds.height))")
    }

    /// Parity with the old list (fleet states ef10a4bf vs 491de6d1: rename-alert, refused-toast,
    /// new-workspace-menu): at its top, the list stays at its top when the bar above it grows and
    /// shrinks back (the search drawer showing for a menu or an alert, then tucking). On PagedList
    /// it ended a drawer's height (52 pt) down, the Needs You title under the bar.
    @Test func theListStaysAtItsTopThroughTheBarGrowingAndShrinking() async throws {
        let (window, list) = try host(count: 30)
        defer { window.isHidden = true }
        try await idle(0.6)
        let root = try #require(window.rootViewController)
        func atTop() -> String? {
            list.layoutIfNeeded()
            let top = -list.adjustedContentInset.top
            return abs(list.contentOffset.y - top) <= 1 ? nil : "offset \(list.contentOffset.y), top \(top)"
        }
        #expect(atTop() == nil, "not at the top after launch: \(atTop() ?? "")")
        root.additionalSafeAreaInsets.top = 52
        try await idle(0.3)
        #expect(atTop() == nil, "not at the top with the bar grown: \(atTop() ?? "")")
        root.additionalSafeAreaInsets.top = 0
        try await idle(0.3)
        #expect(atTop() == nil, "not at the top with the bar back: \(atTop() ?? "")")
    }

    /// The list is its screen's content scroll view (top and bottom), so the search drawer, the
    /// navigation bar's scroll edge and the tab bar's minimize on scroll follow it.
    @Test func theListIsItsScreensContentScrollView() throws {
        let (window, list) = try host(count: 30)
        defer { window.isHidden = true }
        let controller = try #require(WorkspacesListHook.HookView.controller(of: list))
        #expect(controller.contentScrollView(for: .top) === list)
        #expect(controller.contentScrollView(for: .bottom) === list)
        // The old list's keyboard dismissal.
        #expect(list.keyboardDismissMode == .onDrag)
    }

    /// Scrolled to its end, the last row sits above the floating New Task button's room, not under it.
    @Test func theLastRowScrollsClearOfTheFloatingButton() throws {
        let room: CGFloat = 88
        let (window, list) = try host(count: 30, bottomRoom: room)
        defer { window.isHidden = true }
        // To the end as it is once every row and the room have sized: the room's cell sizes when it
        // first shows, so the content grows after the first scroll to the end (fleet aebf5cc8, 8a153f4d:
        // 90 pt short), and the reader scrolls on to the new end, as a finger does.
        var lastContent: CGFloat = -1
        for _ in 0..<5 where abs(list.contentSize.height - lastContent) > 0.5 {
            list.layoutIfNeeded()
            lastContent = list.contentSize.height
            let maxY = list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height
            list.setContentOffset(CGPoint(x: 0, y: max(maxY, -list.adjustedContentInset.top)), animated: false)
            settle(0.3)
        }
        // The list's last cell is the room (its footer), so the last workspace row ends above it.
        let last = try #require(list.visibleCells.max { $0.frame.maxY < $1.frame.maxY }, "no cells drawn")
        #expect(abs(last.frame.height - room) < 1, "the last cell is \(last.frame.height) pt, not the \(room) pt room")
        let visibleBottom = list.contentOffset.y + list.bounds.height - list.adjustedContentInset.bottom
        #expect(last.frame.maxY <= visibleBottom + 1)
    }
}
#endif
