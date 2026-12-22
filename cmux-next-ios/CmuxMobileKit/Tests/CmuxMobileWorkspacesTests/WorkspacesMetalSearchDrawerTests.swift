#if os(iOS)
@testable import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The pull-down search drawer over the Metal list ends where it does over the UICollectionView list. Over a list too
/// short to fill the screen with the field hidden, the collection view puts the tuck's offset back and the drawer
/// stays open (the empty Workspaces screen shows Search); the Metal list's scroll view kept the offset and the
/// drawer closed, so its empty screen had no field (iPhone 17 Pro, 2026-12-22).
@MainActor
@Suite(.serialized) struct WorkspacesMetalSearchDrawerTests {
    /// The search field's height in the drawer.
    static let field: CGFloat = 54

    private func shown(rows: Int) -> (UIWindow, UIScrollView?) {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        let controller = WorkspacesMetalController(control: WorkspacesListControl())
        let view = controller.makeView()
        let screen = UIViewController()
        view.frame = screen.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = screen
        window.makeKeyAndVisible()
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        controller.update(model: WorkspacesApplyPerFrameTests.model(rows, version: 1), actions: actions,
                          animated: false, membershipKey: 0)
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        return (window, controller.list?.scrollView)
    }

    @Test func anEmptyListKeepsTheDrawerOpen() throws {
        let (window, scroll) = shown(rows: 0)
        defer { window.isHidden = true }
        let list = try #require(scroll)
        #expect(PullDownSearchLists.contains(list))
        #expect(!PullDownSearchLists.canHide(Self.field, over: list),
                "content \(list.contentSize.height) in \(list.bounds.height)")
    }

    @Test func aFullListTucksTheField() throws {
        let (window, scroll) = shown(rows: 50)
        defer { window.isHidden = true }
        let list = try #require(scroll)
        #expect(PullDownSearchLists.canHide(Self.field, over: list),
                "content \(list.contentSize.height) in \(list.bounds.height)")
    }

    /// The bars and the drawer arrive as insets after the list is up: a list resting at its top stays at its top,
    /// under none of them, as a UICollectionView does. Read from the old offset, it sat 170 pt under the drawer, which
    /// closed and stayed closed over the empty list.
    @Test(arguments: [0, 50])
    func aRestingListStaysAtItsTopAsTheInsetsArrive(_ rows: Int) throws {
        let (window, scroll) = shown(rows: rows)
        defer { window.isHidden = true }
        let list = try #require(scroll)
        #expect(abs(list.contentOffset.y + list.adjustedContentInset.top) < 0.5)
        list.contentInset.top += 170
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        #expect(abs(list.contentOffset.y + list.adjustedContentInset.top) < 0.5,
                "offset \(list.contentOffset.y), top \(list.adjustedContentInset.top)")
        list.contentInset.top -= 170
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        #expect(abs(list.contentOffset.y + list.adjustedContentInset.top) < 0.5,
                "offset \(list.contentOffset.y), top \(list.adjustedContentInset.top)")
    }

    /// The rule alone: the content plus the insets left with the field hidden must fill the scroll view.
    @Test func theRuleIsTheContentFillingTheScreenWithTheFieldHidden() {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.contentInset = UIEdgeInsets(top: 170, left: 0, bottom: 120, right: 0)
        scroll.contentSize = CGSize(width: 402, height: 874 - 170 + Self.field - 120)
        #expect(PullDownSearchLists.canHide(Self.field, over: scroll))
        scroll.contentSize.height -= 1
        #expect(!PullDownSearchLists.canHide(Self.field, over: scroll))
    }
}
#endif
