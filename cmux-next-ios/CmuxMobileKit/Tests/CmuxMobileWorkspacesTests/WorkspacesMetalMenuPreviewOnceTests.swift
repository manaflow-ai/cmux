#if os(iOS)
@preconcurrency import CmuxMetalList
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// As a menu's dismissal starts, its lifted preview and its dismissal preview are both in the window. While the menu's
/// action moves the row's parts, each frame drew the row once for each of them: two offscreen passes a frame of 1.5 to
/// 2.7 ms each for the 0.58 s of every pin clip's flight (to 0cccd639). One image a row a frame serves both.
@MainActor
@Suite(.serialized) struct WorkspacesMetalMenuPreviewOnceTests {
    private func model(title: String, pinned: Bool = false, version: Int) -> WorkspacesListModel {
        var model = WorkspacesListModel()
        let ids = ["a", "b", "c"]
        model.sections = [ListSectionIDs(id: "recent", items: ids.map { WorkspacesListModel.rowID($0) })]
        for id in ids {
            var ws = Workspace(id: id, macID: "mac-1", title: id == "b" ? title : id, directory: "~/\(id)", branch: "main",
                               tabs: [], lastActivityAt: Date())
            ws.group = nil
            ws.isPinnedInGroup = pinned && id == "b"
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

    @Test func bothPreviewsOfAMovingRowShareOneImageAFrame() throws {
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
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        controller.update(model: model(title: "before", version: 1), actions: actions, animated: false, membershipKey: 0)
        let list = try #require(controller.list)
        list.drawsRowImagesAtOnce()
        list.setNeedsRedraw()
        _ = list.drawWithCommit()
        let id = WorkspacesListModel.rowID("b")
        let interaction = UIContextMenuInteraction(delegate: list)
        let configuration = UIContextMenuConfiguration(identifier: id as NSString, previewProvider: nil, actionProvider: nil)
        let lifted = try #require(list.contextMenuInteraction(interaction, configuration: configuration,
                                                              highlightPreviewForItemWithIdentifier: id as NSString))
        let dismissal = try #require(list.contextMenuInteraction(interaction, configuration: configuration,
                                                                 dismissalPreviewForItemWithIdentifier: id as NSString))
        let liftedView = try #require(lifted.view as? UIImageView)
        let dismissalView = try #require(dismissal.view as? UIImageView)
        window.addSubview(liftedView)
        window.addSubview(dismissalView)
        defer { liftedView.removeFromSuperview(); dismissalView.removeFromSuperview() }

        // The menu's action pins the row and retitles it: its pin scales in, so frames draw the previews anew.
        controller.update(model: model(title: "after, a longer title", pinned: true, version: 2), actions: actions,
                          animated: true, membershipKey: 0)
        controller.applyPending()
        var movingFrames = 0
        let rendersBefore = list.surface.rowRenders
        for _ in 0..<60 {
            list.engine.advance(to: max(list.engine.now, CACurrentMediaTime()) + 1.0 / 60)
            list.setNeedsRedraw()
            let before = list.surface.rowRenders
            _ = list.drawWithCommit()
            #expect(list.surface.rowRenders - before <= 1, "one offscreen pass a frame for both previews of the row")
            let row = list.engine.lastFrame.rows.first { $0.id == id && $0.index != nil }
            if let row, !row.overrides.isEmpty || !row.fadingOut.isEmpty { movingFrames += 1 }
        }
        #expect(list.surface.rowRenders > rendersBefore, "the previews were drawn again for the changed row")
        #expect(movingFrames > 0, "the pin scaled in while both previews showed")
        let liftedNow = try #require(bytes(liftedView.image))
        #expect(liftedNow == bytes(dismissalView.image), "both previews show the row as drawn now")
    }
}
#endif
