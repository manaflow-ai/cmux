#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// The list is its screen's content scroll view for `.top` and `.bottom` (verify/paged-list.md,
/// "Content scroll view"): the navigation bar's search drawer and scroll edge and the tab bar's
/// minimize on scroll follow it. Hosted as the app hosts it: a navigation stack whose screen is a
/// SwiftUI hosting controller holding the PagedList. And VoiceOver's move to a held row
/// (``PagedListControl/accessibilityFocus(_:)``).
@MainActor
@Suite(.serialized) struct PagedListContentScrollViewTests {
    struct Row: Identifiable, Equatable { let id: Int }

    @MainActor @Observable final class Search {
        var on = false
    }

    /// One list, or another in its place (`searching`, as a screen's search swaps its own feed in).
    struct Screen: View {
        var searching = false
        var accessory = false
        var search: Search?
        var body: some View {
            if searching || search?.on == true {
                list(ids: 100 ..< 120, identifier: "contentScroll.search").transition(.opacity)
            } else {
                list(ids: 0 ..< 40, identifier: "contentScroll.main").transition(.opacity)
            }
        }

        @ViewBuilder private func list(ids: Range<Int>, identifier: String) -> some View {
            let base = PagedList(direction: .down, items: ids.map { Row(id: $0) }, phase: .loaded, edge: .end,
                                 loadMore: {}, retry: {}, row: { Text("Row \($0.id)").padding(10) }, empty: { EmptyView() })
                .pagedIdentifier(identifier)
            if accessory {
                base.pagedBottomAccessory { Text("Composer").padding() }
            } else {
                base
            }
        }
    }

    @MainActor final class Host {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let screen: UIHostingController<Screen>
        let navigation: UINavigationController

        init(accessory: Bool = false, search: Search? = nil, screenNames other: UIScrollView? = nil,
             edges: [NSDirectionalRectEdge] = [.top, .bottom]) {
            screen = UIHostingController(rootView: Screen(accessory: accessory, search: search))
            navigation = UINavigationController(rootViewController: screen)
            if let other {
                // The screen's own scroll view, in its view (a chat's keyboard dock).
                screen.view.addSubview(other)
                for edge in edges { screen.setContentScrollView(other, for: edge) }
            }
            window.rootViewController = navigation
            window.makeKeyAndVisible()
        }

        isolated deinit {
            // A finished case leaves no visible window behind for the next one.
            window.isHidden = true
        }

        /// Frames pass with the main queue free: SwiftUI's updates and transitions, posted to the main
        /// queue, run (a nested run loop inside the test's own main-queue job never runs them).
        func settle(_ seconds: TimeInterval = 0.4) async {
            await PagedListContentScrollViewTests.frames(window, seconds)
        }

        func list(_ identifier: String) -> PagedListCollectionView? {
            Self.find(in: window) { ($0 as? PagedListCollectionView)?.accessibilityIdentifier == identifier } as? PagedListCollectionView
        }

        static func find(in view: UIView, _ match: (UIView) -> Bool) -> UIView? {
            if match(view) { return view }
            for sub in view.subviews { if let hit = find(in: sub, match) { return hit } }
            return nil
        }
    }

    static func frames(_ window: UIWindow, _ seconds: TimeInterval) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            window.layoutIfNeeded()
            CATransaction.flush()
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The controllers that name a content scroll view, for a failure's message.
    static func named(_ window: UIWindow) -> String {
        var lines: [String] = []
        func walk(_ controller: UIViewController, _ depth: Int) {
            let top = controller.contentScrollView(for: .top).map { "\(type(of: $0))" } ?? "nil"
            lines.append(String(repeating: "  ", count: depth) + "\(type(of: controller)) top=\(top)")
            for child in controller.children { walk(child, depth + 1) }
        }
        if let root = window.rootViewController { walk(root, 0) }
        return lines.joined(separator: "; ")
    }

    @Test func theListIsItsScreensContentScrollViewForBothEdges() async throws {
        let host = Host()
        await host.settle()
        let list = try #require(host.list("contentScroll.main"), "no list in the screen")
        #expect(host.screen.contentScrollView(for: .top) === list,
                "the screen in the navigation stack doesn't name the list: \(Self.named(host.window))")
        #expect(host.screen.contentScrollView(for: .bottom) === list)
    }

    /// With an accessory the list sits in the library's host controller, a child of the screen: both
    /// name it.
    @Test func aListWithAnAccessoryIsTheScreensContentScrollView() async throws {
        let host = Host(accessory: true)
        await host.settle()
        let list = try #require(host.list("contentScroll.main"), "no list in the screen")
        #expect(host.screen.contentScrollView(for: .top) === list)
        #expect(host.screen.contentScrollView(for: .bottom) === list)
    }

    /// A screen that names its own scroll view keeps it.
    @Test func aScreenThatNamesAnotherScrollViewKeepsIt() async throws {
        let other = UIScrollView()
        let host = Host(screenNames: other)
        await host.settle()
        _ = try #require(host.list("contentScroll.main"), "no list in the screen")
        #expect(host.screen.contentScrollView(for: .top) === other, "a chat's keyboard dock keeps its own scroll view")
        #expect(host.screen.contentScrollView(for: .bottom) === other)
    }

    /// A screen that named its own scroll view for one edge only (the chat's dock names `.top`) keeps
    /// both edges: the list doesn't split them.
    @Test func aScreenThatNamedOneEdgeKeepsBoth() async throws {
        let other = UIScrollView()
        let host = Host(screenNames: other, edges: [.top])
        await host.settle()
        let list = try #require(host.list("contentScroll.main"), "no list in the screen")
        #expect(host.screen.contentScrollView(for: .top) === other)
        #expect(host.screen.contentScrollView(for: .bottom) !== list, "the list took the bottom edge of a screen that names its own")
    }

    /// A scroll view the screen named that left the screen is stale: the list takes the place.
    @Test func aStaleScrollViewIsReplaced() async throws {
        let other = UIScrollView()
        let host = Host(screenNames: other)
        await host.settle()
        let list = try #require(host.list("contentScroll.main"))
        #expect(host.screen.contentScrollView(for: .top) === other)
        other.removeFromSuperview()
        list.nameAsContentScrollView()
        #expect(host.screen.contentScrollView(for: .top) === list, "\(Self.named(host.window))")
        #expect(host.screen.contentScrollView(for: .bottom) === list)
    }

    /// The list in a page of a container (TabsKit's pages, a page view): the page's controller names
    /// it, the container's screen keeps its own.
    @Test func aListInAContainersPageNamesOnlyItsPage() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        defer { window.isHidden = true }
        let container = UIViewController()
        let navigation = UINavigationController(rootViewController: container)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        var pages: [UIHostingController<Screen>] = []
        for x in [0, 402] {
            let page = UIHostingController(rootView: Screen())
            container.addChild(page)
            page.view.frame = CGRect(x: CGFloat(x), y: 0, width: 402, height: 874)
            container.view.addSubview(page.view)
            page.didMove(toParent: container)
            pages.append(page)
        }
        await Self.frames(window, 0.4)
        let lists = pages.map { page in Host.find(in: page.view) { $0 is PagedListCollectionView } }
        #expect(lists.allSatisfy { $0 != nil })
        for (page, list) in zip(pages, lists) {
            #expect(page.contentScrollView(for: .top) === list, "\(Self.named(window))")
        }
        for list in lists {
            #expect(container.contentScrollView(for: .top) !== list, "a page's list named the container's screen")
        }
    }

    /// The screen swaps another list in (a search's own feed): the new one takes the place of the one
    /// that left the window, and the first takes it back when it returns.
    @Test func aListSwappedInTakesThePlaceOfTheOneThatLeft() async throws {
        let host = Host()
        await host.settle()
        let main = try #require(host.list("contentScroll.main"))
        host.screen.rootView = Screen(searching: true)
        await host.settle()
        let search = try #require(host.list("contentScroll.search"), "the search list never showed")
        withExtendedLifetime(main) {
            #expect(host.screen.contentScrollView(for: .top) === search)
            #expect(host.screen.contentScrollView(for: .bottom) === search)
        }
        host.screen.rootView = Screen(searching: false)
        await host.settle()
        let back = try #require(host.list("contentScroll.main"))
        #expect(host.screen.contentScrollView(for: .top) === back)
    }

    /// The same swap on an animation: the new list joins while the old one still fades out; once the
    /// old one leaves, the new one holds the place.
    @Test func anAnimatedSwapEndsOnTheNewList() async throws {
        let search = Search()
        let host = Host(search: search)
        await host.settle()
        _ = try #require(host.list("contentScroll.main"))
        withAnimation(.easeInOut(duration: 0.3)) { search.on = true }
        await host.settle(1)
        #expect(host.list("contentScroll.main") == nil, "the old list never left")
        let found = try #require(host.list("contentScroll.search"), "the search list never showed")
        #expect(host.screen.contentScrollView(for: .top) === found)
        #expect(host.screen.contentScrollView(for: .bottom) === found)
        withAnimation(.easeInOut(duration: 0.3)) { search.on = false }
        await host.settle(1)
        let back = try #require(host.list("contentScroll.main"))
        #expect(host.screen.contentScrollView(for: .top) === back)
    }

    // MARK: VoiceOver focus

    struct FixedRow: View {
        let row: Row
        var body: some View { Text("Row \(row.id)").frame(height: 44) }
    }

    @Test func accessibilityFocusPostsTheHeldRowsCell() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        defer { window.isHidden = true }
        let root = UIViewController()
        window.rootViewController = root
        let controller = PagedListController<Row, FixedRow>(direction: .down, row: { FixedRow(row: $0) },
                                                            edgeView: { _, _ in AnyView(EmptyView()) })
        controller.animatesNewest = false
        let control = PagedListControl<Int>()
        controller.attach(control)
        var posted: [Any] = []
        controller.postLayoutChanged = { posted.append($0) }
        #expect(!control.accessibilityFocus(3), "a list with no rows posted focus")
        controller.collectionView.frame = root.view.bounds
        root.view.addSubview(controller.collectionView)
        window.makeKeyAndVisible()
        controller.update(items: (0 ..< 200).map { Row(id: $0) }, edge: .end)
        await Self.frames(window, 0.2)
        #expect(control.accessibilityFocus(3))
        let path = try #require(controller.collectionView.indexPathsForVisibleItems.first { controller.rowID(at: $0) == 3 })
        let cell = try #require(controller.collectionView.cellForItem(at: path))
        #expect(posted.count == 1)
        #expect((posted.last as? UICollectionViewCell) === cell, "the post's argument is not row 3's cell")
        #expect(!control.accessibilityFocus(5000), "a row the list doesn't hold posted focus")
        #expect(posted.count == 1)
        // Held, scrolled to, then focused, as Reveal in List does.
        var result: PagedListScrollResult?
        control.scrollTo(150, at: .center, animated: false) { result = $0 }
        for _ in 0 ..< 10 where result == nil { await Self.frames(window, 0.02) }
        #expect(result == .arrived, "\(controller.seekTrace)")
        #expect(control.accessibilityFocus(150))
        #expect(posted.count == 2)
        // A control the list let go of posts nothing.
        controller.attach(nil)
        #expect(!control.accessibilityFocus(150))
        #expect(posted.count == 2)
    }
}

/// A screen scrolls to a row far from the reader in a windowed model (I7-4: Reveal in List over
/// 10,000 workspaces): `model.focus(on:)` brings the row in from disk, `scrollTo` waits for it, and
/// while it waits and scrolls the list reports no reading row, so the window never moves back to the
/// old reader and the scroll arrives.
@MainActor
@Suite(.serialized) struct PagedListSeekHoldTests {
    struct Row: Identifiable, Equatable, Sendable, Codable { let id: Int }

    struct RowView: View {
        let row: Row
        var body: some View { Text("Row \(row.id)").frame(height: 44) }
    }

    func drain(_ model: PagedListModel<Row>) async {
        for _ in 0 ..< 4 {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                model.spillStats { _, _, _ in done.resume() }
            }
        }
    }

    @Test func aFarRowBroughtIntoTheWindowIsScrolledToAndTheWindowHolds() async throws {
        let all = (0 ..< 10_000).map { Row(id: $0) }
        let model = PagedListModel<Row>(direction: .down, memory: .window(200)) { _ in
            PagedListPage(items: all, nextCursor: nil)
        }
        await model.loadFirst()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        defer { window.isHidden = true }
        let root = UIViewController()
        window.rootViewController = root
        let controller = PagedListController<Row, RowView>(direction: .down, row: { RowView(row: $0) },
                                                        edgeView: { _, _ in AnyView(EmptyView()) })
        controller.animatesNewest = false
        // A loaded host may take a while to read the window back: no wall-clock bound in the test.
        controller.seekWaitLimit = 30
        let control = PagedListControl<Int>()
        controller.attach(control)
        var reports: [Int] = []
        controller.onReading = { (id: Int) in
            reports.append(id)
            model.reading(id)
        }
        controller.loadMore = { Task { await model.loadMore() } }
        controller.loadNewer = { model.loadNewer() }
        controller.collectionView.frame = root.view.bounds
        root.view.addSubview(controller.collectionView)
        window.makeKeyAndVisible()
        let list = controller.collectionView
        // Frames pass with the main queue free (the list's and the model's main-queue work runs).
        func sync() async {
            await drain(model)
            controller.update(items: model.items, edge: model.edge, newerEdge: model.newerEdge)
            await PagedListContentScrollViewTests.frames(window, 0.06)
        }
        await sync()
        await sync()

        // The reader mid-window.
        var first: PagedListScrollResult?
        control.scrollTo(100, at: .top, animated: false) { first = $0 }
        await sync()
        #expect(first == .arrived)
        #expect(model.readingID == 100, "the list did not report row 100 (\(String(describing: model.readingID)))")

        // Row 2,100 is on disk, 2,000 rows down: the screen brings it in and scrolls to it.
        #expect(!model.items.contains { $0.id == 2_100 })
        #expect(model.focus(on: 2_100))
        var result: PagedListScrollResult?
        let reportedBefore = reports.count
        let asked = Date()
        control.scrollTo(2_100, at: .top, animated: false) { result = $0 }
        #expect(result == nil, "the scroll did not wait for its row")
        for _ in 0 ..< 40 where result == nil { await sync() }
        #expect(result == .arrived, "the scroll ended \(String(describing: result)) after \(Date().timeIntervalSince(asked)) s: \(controller.seekTrace)")
        let during = Array(reports[reportedBefore...])
        #expect(during.allSatisfy { $0 == 2_100 }, "rows reported while the scroll waited or ran: \(during.prefix(8))")
        let frame = try #require(control.frame(of: 2_100))
        #expect(abs(frame.minY - list.adjustedContentInset.top) <= 0.5, "row 2,100's top is at \(frame.minY)")
        // The window stays on the row.
        for _ in 0 ..< 5 { await sync() }
        #expect(model.items.contains { $0.id == 2_100 }, "the window moved back off row 2,100")
        #expect(model.readingID == 2_100)
    }
}
#endif
