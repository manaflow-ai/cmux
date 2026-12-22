#if os(iOS)
@preconcurrency import CmuxMetalList
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// A row's open swipe actions on the Metal list take the rightward swipe, as on the UICollectionView list: the shell
/// closes them instead of opening the team sidebar. The Metal swipe told the shell nothing, so the scenes UI test's
/// rightward swipe over the open actions opened the sidebar and left them open (0351d178).
@MainActor
@Suite(.serialized) struct WorkspacesMetalSwipeDrawerTests {
    private func turn() { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }

    @Test func openActionsAreTheShellsToCloseAndTheDrawerWaitsForTheRowsPan() throws {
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
        defer { window.isHidden = true; RowSwipeActions.shared.closeAll() }
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        let close = UIContextualAction(style: .destructive, title: "Close") { _, _, done in done(true) }
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in UISwipeActionsConfiguration(actions: [close]) },
            refresh: nil
        )
        controller.update(model: WorkspacesApplyPerFrameTests.model(6, version: 1), actions: actions, animated: false,
                          membershipKey: 0)
        view.layoutIfNeeded()
        for _ in 0..<5 { turn() }
        let list = try #require(controller.list)
        #expect((list.scrollView.gestureRecognizers ?? []).contains { $0.name == RowSwipeActions.panName },
                "the drawer's pan waits for a row's pan by this name")

        let id = WorkspacesListModel.rowID("w2")
        #expect(!RowSwipeActions.shared.hasOpenRow)
        controller.openSwipe(id)
        #expect(controller.swipe?.id == id)
        #expect(RowSwipeActions.shared.hasOpenRow, "open, the row is the shell's to close")
        // The shell's rightward swipe over open actions: it closes them (and opens no sidebar).
        RowSwipeActions.shared.closeAll()
        #expect(controller.swipe == nil)
        #expect(!RowSwipeActions.shared.hasOpenRow)

        controller.openSwipe(id)
        controller.closeSwipe(animated: false)
        #expect(!RowSwipeActions.shared.hasOpenRow, "a row closed by the list leaves nothing for the shell")
    }
}
#endif
