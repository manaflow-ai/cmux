#if os(iOS)
@preconcurrency import CmuxMetalList
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// A folded group's count, as the UIKit list's header in the parity run's video (c4bf233a, all three recordings): it
/// shows in the fold's first frame and goes in the unfold's first frame, before the rows move, while the chevron turns.
/// The Metal list's batch apply faded it in and out on the 0.35 s part spring (still half there 30 ms into the unfold).
@MainActor
@Suite(.serialized) struct WorkspacesMetalFoldCountTests {
    private static let count: ListTag = "count"

    private func mounted() -> (UIWindow, WorkspacesMetalController, WorkspacesCollectionActions) {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        let controller = WorkspacesMetalController(control: WorkspacesListControl())
        let view = controller.makeView()
        let screen = UIViewController()
        view.frame = screen.view.bounds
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

    /// The group open (its rows under it) or folded (the rows gone, the header counting them).
    private func model(folded: Bool, version: Int) -> WorkspacesListModel {
        let group = MacWorkspaceGroup(id: "g", name: "Ship", isCollapsed: folded)
        let rows = folded ? [] : ["m", "n"]
        var model = WorkspacesListModel()
        model.sections = [ListSectionIDs(id: "recent", items: ["group.g"] + (rows + ["o"]).map { WorkspacesListModel.rowID($0) })]
        model.items["group.g"] = .group(WorkspaceGroupHeaderModel(group: group, macID: "mac-1", count: 2, canEdit: true))
        for id in rows + ["o"] {
            model.items[WorkspacesListModel.rowID(id)] = WorkspacesMetalDragTests.row(id, group: id == "o" ? nil : group)
        }
        model.version = version
        return model
    }

    private func header(_ list: MetalListView) throws -> ListVisibleRow {
        try #require(list.engine.lastFrame.rows.first { $0.id == "group.g" })
    }

    private func shows(_ row: ListVisibleRow) -> Bool { row.display.items.contains { $0.tag == Self.count } }
    private func fades(_ row: ListVisibleRow) -> Bool {
        row.fadingOut.contains { $0.display.items[$0.item].tag == Self.count }
    }

    @Test func theCountShowsWholeInTheFoldsFirstFrame() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        controller.update(model: model(folded: false, version: 1), actions: actions, animated: false, membershipKey: 0)
        let list = try #require(controller.list)
        _ = list.drawWithCommit()  // the mount may have drawn it already
        #expect(try !shows(header(list)), "an open group shows no count")

        controller.update(model: model(folded: true, version: 2), actions: actions, animated: true, membershipKey: 0)
        controller.applyPending()
        list.setNeedsRedraw()
        #expect(list.drawWithCommit())
        let first = try header(list)
        #expect(shows(first), "the count is in the fold's first frame")
        #expect(first.overrides[Self.count] == nil, "whole, not fading in")
        #expect(first.overrides["chevron"] != nil, "the chevron still turns")
    }

    @Test func theCountGoesInTheUnfoldsFirstFrame() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        controller.update(model: model(folded: true, version: 1), actions: actions, animated: false, membershipKey: 0)
        let list = try #require(controller.list)
        _ = list.drawWithCommit()  // the mount may have drawn it already
        #expect(try shows(header(list)))

        controller.update(model: model(folded: false, version: 2), actions: actions, animated: true, membershipKey: 0)
        controller.applyPending()
        list.setNeedsRedraw()
        #expect(list.drawWithCommit())
        let first = try header(list)
        #expect(!shows(first) && !fades(first), "gone at once, not fading out")
        #expect(first.overrides["chevron"] != nil, "the chevron still turns")
    }

    @Test func theFoldsCountCurveIsNone() {
        #expect(WorkspacesMetalController.motion.primitiveCurves[Self.count] == ListCurve.none)
    }
}
#endif
