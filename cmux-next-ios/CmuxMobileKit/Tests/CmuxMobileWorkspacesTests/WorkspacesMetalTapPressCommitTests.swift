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

/// A quick tap on a group header: the UIKit list's fill shows at the refresh after the touch-up, the count a frame
/// later. The Metal list left its fill for the display link and wrote the fold in the same turn, and the fill showed
/// with the count, 52 to 72 ms after the touch-up (the UIKit fill 9 to 70 ms) in five parity runs. The fill's frame is
/// drawn before the tap's action writes the fold (`WorkspacesMetalController.showsTapPressNow`).
@MainActor
@Suite(.serialized) struct WorkspacesMetalTapPressCommitTests {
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

    private func grouped() -> WorkspacesListModel {
        let group = MacWorkspaceGroup(id: "g", name: "Ship")
        var model = WorkspacesListModel()
        let rows = ["m", "n", "o"]
        model.sections = [ListSectionIDs(id: "recent", items: ["group.g"] + rows.map { WorkspacesListModel.rowID($0) })]
        model.items["group.g"] = .group(WorkspaceGroupHeaderModel(group: group, macID: "mac-1", count: 2, canEdit: true))
        for id in rows {
            model.items[WorkspacesListModel.rowID(id)] = WorkspacesMetalDragTests.row(id, group: id == "o" ? nil : group)
        }
        model.version = 1
        return model
    }

    private static func pressFill(_ list: MetalListView) -> Bool {
        list.engine.lastFrame.rows.first { $0.id == "group.g" }?.display.items
            .contains { $0.tag == WorkspacesMetalController.pressFillTag } == true
    }

    @Test func aQuickTapsFillIsDrawnBeforeTheTapWritesItsFold() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        controller.update(model: grouped(), actions: actions, animated: false, membershipKey: 0)
        let list = try #require(controller.list)
        _ = list.drawWithCommit()
        #expect(!Self.pressFill(list))
        let before = list.surface.frameSerial
        var atWrite: (serial: Int, fill: Bool)?
        controller.metal = WorkspacesMetalActions(
            tap: { _, _ in atWrite = (list.surface.frameSerial, Self.pressFill(list)) },
            pressBegan: { _, _ in },
            accessibility: { _, _, _ in }
        )

        list.onSelect?("group.g")

        let seen = try #require(atWrite, "the tap writes its fold")
        #expect(seen.serial == before + 1, "the fill's frame is drawn in the tap's turn, before the fold's write")
        #expect(seen.fill, "and it shows the header's fill")
        #expect(controller.tapPress.releases && list.engine.pressedID == "group.g", "held for the fold's frames")
    }

    /// A tap on a workspace row (it opens the workspace) draws nothing ahead of its action: only a header's fold has a
    /// tap fill.
    @Test func aTapOnARowDrawsNoFrameAheadOfItsAction() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        controller.update(model: grouped(), actions: actions, animated: false, membershipKey: 0)
        let list = try #require(controller.list)
        _ = list.drawWithCommit()
        let before = list.surface.frameSerial
        var atAction: Int?
        controller.metal = WorkspacesMetalActions(
            tap: { _, _ in atAction = list.surface.frameSerial },
            pressBegan: { _, _ in },
            accessibility: { _, _, _ in }
        )

        list.onSelect?(WorkspacesListModel.rowID("m"))

        #expect(atAction == before)
    }
}
#endif
