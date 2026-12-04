#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import Testing
import UIKit

/// The pull-down search names the screen's list its content scroll view: the navigation bar's
/// search drawer (`.searchable(placement: .navigationBarDrawer)`) follows the controller's
/// `contentScrollView(for: .top)`. A SwiftUI `List` is found without it; a list in its own hosted
/// controller (Home's rows on ``PagedList``) was not, so the drawer stayed open over the rows and the
/// tuck undid itself.
@MainActor
@Suite(.serialized) struct PullDownSearchContentScrollViewTests {
    /// A navigation stack whose screen has the search and holds the list inside a child controller
    /// (as SwiftUI hosts `PagedListHostController` under the screen's hosting controller).
    @MainActor final class Host {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let screen = UIViewController()
        let child = UIViewController()
        let list = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewFlowLayout())

        init(screenNames other: UIScrollView? = nil) {
            screen.navigationItem.searchController = UISearchController(searchResultsController: nil)
            let navigation = UINavigationController(rootViewController: screen)
            window.rootViewController = navigation
            window.makeKeyAndVisible()
            if let other { screen.setContentScrollView(other, for: .top) }
            screen.addChild(child)
            child.view.frame = screen.view.bounds
            screen.view.addSubview(child.view)
            child.didMove(toParent: screen)
            list.frame = child.view.bounds
            child.view.addSubview(list)
        }

        func close() { window.isHidden = true }
    }

    @Test func theListIsNamedUpToTheScreenWithTheSearch() {
        let host = Host()
        defer { host.close() }
        PullDownSearch.Probe.nameContentScrollView(host.list, from: host.child)
        #expect(host.screen.contentScrollView(for: .top) === host.list,
                "the screen with the search names the list, so the search drawer follows it")
        #expect(host.child.contentScrollView(for: .top) === host.list)
    }

    @Test func aScreenThatNamesAnotherScrollViewKeepsIt() {
        let other = UIScrollView()
        let host = Host(screenNames: other)
        defer { host.close() }
        PullDownSearch.Probe.nameContentScrollView(host.list, from: host.child)
        #expect(host.screen.contentScrollView(for: .top) === other, "a screen that names its own keeps it")
    }
}
#endif
