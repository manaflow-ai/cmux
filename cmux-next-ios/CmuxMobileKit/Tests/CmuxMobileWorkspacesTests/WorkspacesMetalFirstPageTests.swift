#if os(iOS)
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Metal list's first frame draws the owner's first page alone, as the UICollectionView list mounts it, and the
/// whole list follows that frame: converting and estimating 5000 rows first made the first frame wait for them.
@MainActor
@Suite(.serialized) struct WorkspacesMetalFirstPageTests {
    private func host(whole: Int) -> (UIWindow, WorkspacesMetalController, WorkspacesCollectionActions) {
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
        var actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        actions.modelForPages = { _ in WorkspacesApplyPerFrameTests.model(whole, version: 2) }
        return (window, controller, actions)
    }

    private static func firstPage() -> WorkspacesListModel {
        var page = WorkspacesApplyPerFrameTests.model(WorkspacesListPages.size, version: 1)
        page.hasMore = true
        page.pageWindow = 0..<WorkspacesListPages.size
        return page
    }

    private func rows(_ controller: WorkspacesMetalController) -> Int {
        controller.list?.engine.snapshot.sections.reduce(0) { $0 + $1.rows.count } ?? 0
    }

    @Test func theFirstFrameDrawsTheFirstPageAndTheWholeListFollows() {
        let (window, controller, actions) = host(whole: 5000)
        defer { window.isHidden = true }
        controller.update(model: Self.firstPage(), actions: actions, animated: false, membershipKey: 0)
        #expect(rows(controller) == WorkspacesListPages.size)
        #expect(controller.snapshots.rowsConverted == WorkspacesListPages.size)
        let deadline = Date().addingTimeInterval(5)
        while rows(controller) < 5000, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        #expect(rows(controller) == 5000)
        #expect(controller.list?.engine.index(of: WorkspacesListModel.rowID("w4999")) != nil)
    }

    /// Once the list holds rows, a model of some pages is traded for the whole list's at once, as before.
    @Test func aLaterModelOfSomePagesIsTradedAtOnce() {
        let (window, controller, actions) = host(whole: 800)
        defer { window.isHidden = true }
        controller.update(model: WorkspacesApplyPerFrameTests.model(300, version: 1), actions: actions, animated: false,
                          membershipKey: 0)
        #expect(rows(controller) == 300)
        var later = Self.firstPage()
        later.version = 3
        controller.update(model: later, actions: actions, animated: false, membershipKey: 0)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        #expect(rows(controller) == 800)
        #expect(!controller.wholeAfterFirstFrame)
    }
}
#endif
