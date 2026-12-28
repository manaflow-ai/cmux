#if os(iOS)
@preconcurrency import CmuxMetalList
@preconcurrency import CmuxMetalListCore
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The list bench's n5000 open applied one model twice (SwiftUI updates the view twice as it mounts): a second whole
/// snapshot and selection pass over every row, for a model the list already showed. It is skipped
/// (`WorkspacesMetalController.showsAlready`).
@MainActor
@Suite(.serialized) struct WorkspacesMetalShownAgainTests {
    private func mounted() -> (UIWindow, WorkspacesMetalController, WorkspacesCollectionActions) {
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
        window.layoutIfNeeded()
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        return (window, controller, actions)
    }

    /// A numbered model of `count` rows (as the owner's list models are).
    private func numbered(_ count: Int, version: Int) -> WorkspacesListModel {
        var model = WorkspacesListModel()
        let ids = (0..<count).map { "w\($0)" }
        model.sections = [ListSectionIDs(id: "recent", items: ids.map { WorkspacesListModel.rowID($0) })]
        for id in ids { model.items[WorkspacesListModel.rowID(id)] = WorkspacesMetalDragTests.row(id) }
        model.version = version
        model.serial = WorkspacesListModel.nextSerial()
        return model
    }

    @Test func theModelShownGivenAgainAppliesNothing() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let model = numbered(40, version: 1)
        controller.update(model: model, actions: actions, animated: false, membershipKey: 0)
        controller.applyPending()
        let list = try #require(controller.list)
        let applies = controller.applyCount
        let snapshotted = controller.snapshots.rowsSnapshotted
        let applied = list.engine.counters.rowsApplied
        #expect(applies >= 1)

        controller.update(model: model, actions: actions, animated: false, membershipKey: 0)
        controller.applyPending()

        #expect(controller.applyCount == applies, "no second apply")
        #expect(controller.snapshots.rowsSnapshotted == snapshotted, "no second whole snapshot")
        #expect(list.engine.counters.rowsApplied == applied)
        #expect(controller.pending == nil)
    }

    @Test func aNewModelOrAMembershipChangeStillApplies() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let model = numbered(40, version: 1)
        controller.update(model: model, actions: actions, animated: false, membershipKey: 0)
        controller.applyPending()
        let applies = controller.applyCount

        controller.update(model: numbered(41, version: 2), actions: actions, animated: false, membershipKey: 0)
        controller.applyPending()
        #expect(controller.applyCount == applies + 1, "a new model applies")
        #expect(controller.shownItemIDs(inSection: "recent").count == 41)

        let again = numbered(41, version: 2)
        controller.update(model: again, actions: actions, animated: false, membershipKey: 0)
        controller.applyPending()
        #expect(controller.applyCount == applies + 2, "a new serial applies, even at the version shown")
        controller.update(model: again, actions: actions, animated: false, membershipKey: 1)
        controller.applyPending()
        #expect(controller.applyCount == applies + 3, "a membership change applies the same model")
    }

    @Test func theRuleNeverSkipsAnUnnumberedWaitingOrHeldModel() {
        typealias C = WorkspacesMetalController
        #expect(C.showsAlready(serial: 7, version: 3, lastSerial: 7, shownVersion: 3, waiting: false,
                               membershipChanged: false, heldOrder: false))
        #expect(!C.showsAlready(serial: 0, version: 3, lastSerial: 0, shownVersion: 3, waiting: false,
                                membershipChanged: false, heldOrder: false), "a model nobody numbered")
        #expect(!C.showsAlready(serial: 7, version: 3, lastSerial: 7, shownVersion: -1, waiting: false,
                                membershipChanged: false, heldOrder: false), "an order no model has (a drop)")
        #expect(!C.showsAlready(serial: 7, version: 3, lastSerial: 7, shownVersion: 3, waiting: true,
                                membershipChanged: false, heldOrder: false), "a model waiting")
        #expect(!C.showsAlready(serial: 7, version: 3, lastSerial: 7, shownVersion: 3, waiting: false,
                                membershipChanged: false, heldOrder: true), "a held reorder")
        #expect(!C.showsAlready(serial: 7, version: 3, lastSerial: 6, shownVersion: 3, waiting: false,
                                membershipChanged: false, heldOrder: false), "another model")
    }
}
#endif
