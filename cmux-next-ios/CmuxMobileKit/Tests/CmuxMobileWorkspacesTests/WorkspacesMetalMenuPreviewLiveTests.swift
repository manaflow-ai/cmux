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

/// A menu's preview shows the row as the list has it now. The UIKit list's menu lifts and flies back the cell itself,
/// so the pin the menu's action made shows in the dismissal preview as it lands (the pin clip at 68255119: the pin as
/// the dismissal ended). The Metal preview was the row's image from the menu's start: the row showed without its pin
/// for 0.75 s after the dismissal ended, until the system took the preview away.
@MainActor
@Suite(.serialized) struct WorkspacesMetalMenuPreviewLiveTests {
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

    private func model(title: String, version: Int) -> WorkspacesListModel {
        var model = WorkspacesListModel()
        let ids = ["a", "b", "c"]
        model.sections = [ListSectionIDs(id: "recent", items: ids.map { WorkspacesListModel.rowID($0) })]
        for id in ids {
            var ws = Workspace(id: id, macID: "mac-1", title: id == "b" ? title : id, directory: "~/\(id)", branch: "main",
                               tabs: [], lastActivityAt: Date())
            ws.group = nil
            model.items[WorkspacesListModel.rowID(id)] = .row(WorkspaceRowModel(
                workspace: ws, status: .idle, isStale: false, tracksMacData: false, canManage: true, canArrange: true,
                canDuplicate: true, canMoveUp: false, canMoveDown: false))
        }
        model.version = version
        return model
    }

    private func bytes(_ image: UIImage?) -> Data? {
        guard let cg = image?.cgImage, let data = cg.dataProvider?.data else { return nil }
        return data as Data
    }

    @Test func theDismissalPreviewShowsTheRowAsTheListHasItNow() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        controller.update(model: model(title: "before", version: 1), actions: actions, animated: false, membershipKey: 0)
        let list = try #require(controller.list)
        // Images drawn as asked for: a still row's new image otherwise lands a GPU pass later (`+HoldImages`).
        list.drawsRowImagesAtOnce()
        list.setNeedsRedraw()
        _ = list.drawWithCommit()
        let id = WorkspacesListModel.rowID("b")
        #expect(list.engine.lastFrame.rows.contains { $0.id == id && $0.index != nil }, "the row is drawn")
        let interaction = UIContextMenuInteraction(delegate: list)
        let configuration = UIContextMenuConfiguration(identifier: id as NSString, previewProvider: nil, actionProvider: nil)
        let targeted = try #require(list.contextMenuInteraction(interaction, configuration: configuration,
                                                                dismissalPreviewForItemWithIdentifier: id as NSString))
        let preview = try #require(targeted.view as? UIImageView)
        // The fill is the preview's own; the system's platter is clear, so nothing opaque stays over the row when the
        // system takes the preview away a commit before its platter.
        #expect(targeted.parameters.backgroundColor == .clear)
        #expect(preview.backgroundColor == .systemBackground)
        // The system shows it: in a window, the row under it clear.
        window.addSubview(preview)
        defer { preview.removeFromSuperview() }
        #expect(list.engine.previewedRows.contains(id))
        let shownFirst = try #require(bytes(preview.image))

        // The menu's action changes the row while the preview shows.
        controller.update(model: model(title: "after, a longer title", version: 2), actions: actions, animated: true,
                          membershipKey: 0)
        controller.applyPending()
        list.setNeedsRedraw()
        _ = list.drawWithCommit()
        // Drawn on until the row's parts are still (a change crossfades its text).
        for _ in 0..<60 {
            list.engine.advance(to: max(list.engine.now, CACurrentMediaTime()) + 1.0 / 60)
            list.setNeedsRedraw()
            _ = list.drawWithCommit()
        }
        let shownNow = try #require(bytes(preview.image))
        #expect(shownNow != shownFirst, "the preview shows the changed row")
        let row = try #require(list.engine.lastFrame.rows.first { $0.id == id && $0.index != nil })
        #expect(row.overrides.isEmpty && row.fadingOut.isEmpty, "the row's parts are still")
        let image = try #require(list.surface.renderRow(id))
        #expect(bytes(UIImage(cgImage: image)) == shownNow, "the preview is the row as drawn now")
    }
}
#endif
