#if os(iOS)
@preconcurrency import CmuxMetalList
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Metal list lifts a row through the system's drag, beside the row menu, as the UICollectionView list does: a
/// long press shows the menu's preview and a move then lifts the row. Its own long press lifted only on a move before
/// the menu (0.3 to 0.5 s); after the preview the menu took the touch, and the hold-then-move that lifts a row on
/// the UIKit list did nothing (WorkspacesMetalParityUITests, 2026-12-22).
@MainActor
@Suite(.serialized) struct WorkspacesMetalSystemDragTests {
    private func turn() { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }

    @Test func aRowLiftsThroughTheSystemDragBesideItsMenu() throws {
        let controller = WorkspacesMetalController(control: WorkspacesListControl())
        let view = controller.makeView()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let screen = UIViewController()
        window.rootViewController = screen
        view.frame = screen.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(view)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        var model = WorkspacesApplyPerFrameTests.model(6, version: 1)
        model.items["title.recent"] = .title("Workspaces")
        model.sections[0].items.insert("title.recent", at: 0)
        controller.update(model: model, actions: actions, animated: false, membershipKey: 0)
        view.layoutIfNeeded()
        for _ in 0..<5 { turn() }
        let list = try #require(controller.list)
        let interactions = list.scrollView.interactions
        let drag = try #require(interactions.compactMap { $0 as? UIDragInteraction }.first)
        #expect(drag.isEnabled, "a drag interaction is off on iPhone unless enabled")
        #expect(interactions.contains { $0 is UIContextMenuInteraction }, "the menu beside it")
        // No gesture of the list's own lifts a row any more.
        #expect(!(list.scrollView.gestureRecognizers ?? []).contains { $0 is UILongPressGestureRecognizer && $0.delegate === list })

        let rows = list.engine.drawnRows
        let row = try #require(rows.first { $0.id == WorkspacesListModel.rowID("w2") })
        #expect(list.systemDragRow(at: CGPoint(x: row.frame.midX, y: row.frame.midY)) == row.id)
        let title = try #require(rows.first { $0.id == "title.recent" })
        #expect(list.systemDragRow(at: CGPoint(x: title.frame.midX, y: title.frame.midY)) == nil, "a title does not lift")
        list.dragEnabled = false
        #expect(list.systemDragRow(at: CGPoint(x: row.frame.midX, y: row.frame.midY)) == nil)
    }
}
#endif
