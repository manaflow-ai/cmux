#if os(iOS)
@preconcurrency import CmuxMetalList
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Metal list's swipe actions as the UICollectionView list's system swipe has them:
/// - the swipe begins only for a mostly horizontal pan (e3fc38f4 renamed the pan for the shell, and the controller's
///   gate still looked for the old name, so every pan began a swipe);
/// - the first action (Close) sits at the trailing edge, as UIKit lays trailing actions out (the Metal list laid them
///   out first-left, so Close sat beside the row);
/// - an open row shows its live state (it showed the image taken when it opened).
@MainActor
@Suite(.serialized) struct WorkspacesMetalSwipeParityTests {
    private func turn() { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }

    private struct Host {
        let controller: WorkspacesMetalController
        let window: UIWindow
        let actions: WorkspacesCollectionActions
    }

    private func host() -> Host {
        RowSwipeActions.shared.closeAll()
        let controller = WorkspacesMetalController(control: WorkspacesListControl())
        let view = controller.makeView()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let screen = UIViewController()
        window.rootViewController = screen
        view.frame = screen.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(view)
        window.makeKeyAndVisible()
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        // The UIKit list's order: Close, Mark as Read, Rename.
        let close = UIContextualAction(style: .destructive, title: "Close") { _, _, done in done(true) }
        let mark = UIContextualAction(style: .normal, title: "Mark as Read") { _, _, done in done(true) }
        let rename = UIContextualAction(style: .normal, title: "Rename") { _, _, done in done(true) }
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in
                let configuration = UISwipeActionsConfiguration(actions: [close, mark, rename])
                configuration.performsFirstActionWithFullSwipe = false
                return configuration
            },
            refresh: nil
        )
        controller.update(model: WorkspacesApplyPerFrameTests.model(6, version: 1), actions: actions, animated: false,
                          membershipKey: 0)
        view.layoutIfNeeded()
        for _ in 0..<5 { turn() }
        return Host(controller: controller, window: window, actions: actions)
    }

    @Test func aPanAtRestIsNoSwipe() throws {
        let host = host()
        defer { host.window.isHidden = true; RowSwipeActions.shared.closeAll() }
        let list = try #require(host.controller.list)
        let pan = try #require((list.scrollView.gestureRecognizers ?? [])
            .first { $0.name == RowSwipeActions.panName } as? UIPanGestureRecognizer)
        // No horizontal motion: the controller's gate says no (it said yes to every pan when it missed the name).
        #expect(host.controller.gestureRecognizerShouldBegin(pan) == false)
    }

    @Test func theFirstActionSitsAtTheTrailingEdge() throws {
        let host = host()
        defer { host.window.isHidden = true; RowSwipeActions.shared.closeAll() }
        let id = WorkspacesListModel.rowID("w2")
        host.controller.openSwipe(id)
        let swipe = try #require(host.controller.swipe)
        host.controller.setSwipeOffset(-swipe.openWidth, animated: false)
        let frames = swipe.buttons.map(\.frame)
        #expect(swipe.buttons.map(\.accessibilityLabel) == ["Close", "Mark as Read", "Rename"])
        // Left to right on screen: Rename, Mark as Read, Close (UIKit's trailing order).
        #expect(frames[2].maxX <= frames[1].minX + 0.5)
        #expect(frames[1].maxX <= frames[0].minX + 0.5)
        #expect(abs(frames[0].maxX - swipe.container.bounds.width) < 0.5, "Close is at the trailing edge")
    }

    @Test func anOpenRowShowsItsLiveState() throws {
        let host = host()
        defer { host.window.isHidden = true; RowSwipeActions.shared.closeAll() }
        let id = WorkspacesListModel.rowID("w2")
        host.controller.openSwipe(id)
        let swipe = try #require(host.controller.swipe)
        let before = try #require(swipe.row.image)
        let shown = swipe.display
        host.controller.update(model: WorkspacesApplyPerFrameTests.model(6, titles: [2: "renamed while open"], version: 2),
                               actions: host.actions, animated: false, membershipKey: 0)
        for _ in 0..<10 { turn() }
        #expect(host.controller.swipe === swipe, "the row stays open")
        #expect(swipe.display !== shown, "the open row took the row's new layout")
        #expect(swipe.row.image !== before, "the open row's image was drawn again")
    }
}
#endif
