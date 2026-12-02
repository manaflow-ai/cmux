#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// The list is its screen's content scroll view: the navigation bar's search drawer
/// (`.searchable(placement: .navigationBarDrawer)`, Home's and Workspaces' pull-down search) and its
/// scroll edge follow the controller's `contentScrollView(for: .top)`. A list that never named itself
/// left the drawer open over the rows and the pull-down search's tuck undid itself (#47121's notes).
@MainActor
@Suite(.serialized) struct PagedListContentScrollViewTests {
    struct Row: Identifiable, Equatable { let id: Int }

    /// A navigation stack whose screen holds the list inside a child controller (as SwiftUI hosts
    /// `PagedListHostController` under the screen's hosting controller).
    @MainActor final class Host {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let screen = UIViewController()
        let child = UIViewController()
        let controller = PagedListController<Row, Text>(direction: .down, row: { Text("Row \($0.id)") },
                                                        edgeView: { _, _ in AnyView(EmptyView()) })

        init(screenNames other: UIScrollView? = nil) {
            let navigation = UINavigationController(rootViewController: screen)
            window.rootViewController = navigation
            if let other { screen.setContentScrollView(other, for: .top) }
            screen.addChild(child)
            child.view.frame = screen.view.bounds
            screen.view.addSubview(child.view)
            child.didMove(toParent: screen)
            controller.collectionView.frame = child.view.bounds
            window.makeKeyAndVisible()
            child.view.addSubview(controller.collectionView)
            controller.update(items: (0 ..< 40).map { Row(id: $0) }, edge: .end)
            controller.collectionView.layoutIfNeeded()
        }

        func close() { window.isHidden = true }
    }

    @Test func theListNamesItselfTheScreensContentScrollView() {
        let host = Host()
        defer { host.close() }
        #expect(host.screen.contentScrollView(for: .top) === host.controller.collectionView,
                "the screen in the navigation stack names the list, so the search drawer follows it")
        #expect(host.child.contentScrollView(for: .top) === host.controller.collectionView)
    }

    @Test func aScreenThatNamesAnotherScrollViewKeepsIt() {
        let other = UIScrollView()
        let host = Host(screenNames: other)
        defer { host.close() }
        #expect(host.screen.contentScrollView(for: .top) === other, "a chat's keyboard dock keeps its own scroll view")
    }
}
#endif
