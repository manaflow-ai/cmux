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

    /// One list, or another in its place (`searching`, as a screen's search swaps its own feed in).
    struct Screen: View {
        var searching = false
        var accessory = false
        var body: some View {
            if searching {
                list(ids: 100 ..< 120, identifier: "contentScroll.search")
            } else {
                list(ids: 0 ..< 40, identifier: "contentScroll.main")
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

        init(accessory: Bool = false, screenNames other: UIScrollView? = nil) {
            screen = UIHostingController(rootView: Screen(accessory: accessory))
            navigation = UINavigationController(rootViewController: screen)
            if let other {
                screen.setContentScrollView(other, for: .top)
                screen.setContentScrollView(other, for: .bottom)
            }
            window.rootViewController = navigation
            window.makeKeyAndVisible()
            settle()
        }

        isolated deinit {
            // A finished case leaves no visible window behind for the next one.
            window.isHidden = true
        }

        func settle(_ seconds: TimeInterval = 0.4) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                window.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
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

    @Test func theListIsItsScreensContentScrollViewForBothEdges() throws {
        let host = Host()
        let list = try #require(host.list("contentScroll.main"), "no list in the screen")
        #expect(host.screen.contentScrollView(for: .top) === list,
                "the screen in the navigation stack doesn't name the list (\(String(describing: host.screen.contentScrollView(for: .top))))")
        #expect(host.screen.contentScrollView(for: .bottom) === list)
    }

    /// With an accessory the list sits in the library's host controller, a child of the screen: both
    /// name it.
    @Test func aListWithAnAccessoryIsTheScreensContentScrollView() throws {
        let host = Host(accessory: true)
        let list = try #require(host.list("contentScroll.main"), "no list in the screen")
        #expect(host.screen.contentScrollView(for: .top) === list)
        #expect(host.screen.contentScrollView(for: .bottom) === list)
    }

    /// A screen that names its own scroll view keeps it.
    @Test func aScreenThatNamesAnotherScrollViewKeepsIt() throws {
        let other = UIScrollView()
        let host = Host(screenNames: other)
        _ = try #require(host.list("contentScroll.main"), "no list in the screen")
        #expect(host.screen.contentScrollView(for: .top) === other, "a chat's keyboard dock keeps its own scroll view")
        #expect(host.screen.contentScrollView(for: .bottom) === other)
    }

    /// The screen swaps another list in (a search's own feed): the new one takes the place of the one
    /// that left the window, and the first takes it back when it returns.
    @Test func aListSwappedInTakesThePlaceOfTheOneThatLeft() throws {
        let host = Host()
        let main = try #require(host.list("contentScroll.main"))
        host.screen.rootView = Screen(searching: true)
        host.settle()
        let search = try #require(host.list("contentScroll.search"), "the search list never showed")
        withExtendedLifetime(main) {
            #expect(host.screen.contentScrollView(for: .top) === search)
            #expect(host.screen.contentScrollView(for: .bottom) === search)
        }
        host.screen.rootView = Screen(searching: false)
        host.settle()
        let back = try #require(host.list("contentScroll.main"))
        #expect(host.screen.contentScrollView(for: .top) === back)
    }

    // MARK: VoiceOver focus

    @Test func accessibilityFocusPostsTheHeldRowsCell() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        defer { window.isHidden = true }
        let root = UIViewController()
        window.rootViewController = root
        let controller = PagedListController<Row, Text>(direction: .down, row: { Text("Row \($0.id)") },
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
        for _ in 0 ..< 6 {
            controller.collectionView.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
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
        for _ in 0 ..< 10 where result == nil {
            controller.collectionView.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        #expect(result == .arrived)
        #expect(control.accessibilityFocus(150))
        #expect(posted.count == 2)
        // A control the list let go of posts nothing.
        controller.attach(nil)
        #expect(!control.accessibilityFocus(150))
        #expect(posted.count == 2)
    }
}
#endif
