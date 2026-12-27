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

/// A held row shows its press fill until it lifts, as the UIKit list's row button (`RowPressStyle`): the parity clips at
/// be014947 showed the UIKit row gray for the 0.25 s before every drag's lift and every menu, and the Metal row plain
/// (its 0.05 s press never begins on a row with a menu). The lift takes the row unpressed, from an image drawn as the
/// menu's highlight began, not drawn again at the lift (a render at the lift held the slot empty 35 ms).
@MainActor
@Suite(.serialized) struct WorkspacesMetalHoldPressTests {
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
            menu: { _, _ in UIMenu(children: [UIAction(title: "Rename") { _ in }]) },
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

    private func shown(_ controller: WorkspacesMetalController, _ actions: WorkspacesCollectionActions) throws -> MetalListView {
        controller.update(model: grouped(), actions: actions, animated: false, membershipKey: 0)
        let list = try #require(controller.list)
        list.setNeedsRedraw()
        _ = list.drawWithCommit()
        return list
    }

    /// The menu's interaction asking for the menu of the row at `id`'s centre, as it does once a hold passes the scroll
    /// view's touch delay.
    @discardableResult
    private func hold(_ list: MetalListView, _ interaction: UIContextMenuInteraction, on id: String) throws
        -> UIContextMenuConfiguration? {
        let row = try #require(list.engine.lastFrame.rows.first { $0.id == id && $0.index != nil })
        let point = list.scrollView.convert(CGPoint(x: row.frame.midX, y: row.frame.midY), from: list)
        return list.contextMenuInteraction(interaction, configurationForMenuAtLocation: point)
    }

    private func drawnPressed(_ list: MetalListView, _ id: String) -> Bool {
        list.engine.lastFrame.rows.first { $0.id == id && $0.index != nil }?.display.key.state.contains(.pressed) == true
    }

    private func bytes(_ image: UIImage?) -> Data? {
        guard let cg = image?.cgImage, let data = cg.dataProvider?.data else { return nil }
        return data as Data
    }

    @Test func aHeldRowShowsItsPressUntilItsMenuShows() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try shown(controller, actions)
        let id = WorkspacesListModel.rowID("o")
        let interaction = UIContextMenuInteraction(delegate: list)
        #expect(!drawnPressed(list, id))

        let configuration = try #require(try hold(list, interaction, on: id), "the row has its menu")
        #expect(list.engine.pressedID == id, "the held row shows its press")
        #expect(list.drawWithCommit())
        #expect(drawnPressed(list, id), "drawn with the press fill, as the UIKit row under a held finger")
        // The highlight preview is the row as the list draws it now: pressed, as the UIKit list's live cell.
        let highlight = try #require(list.contextMenuInteraction(interaction, configuration: configuration,
                                                                 highlightPreviewForItemWithIdentifier: id as NSString))
        let pressed = try #require(list.surface.renderRow(id))
        #expect(bytes((highlight.view as? UIImageView)?.image) == bytes(UIImage(cgImage: pressed)))

        list.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: nil)
        #expect(list.engine.pressedID == nil, "the menu showing lets the press go")
    }

    @Test func theLiftTakesTheRowUnpressedFromTheImageDrawnAsTheHoldBegan() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try shown(controller, actions)
        let id = WorkspacesListModel.rowID("o")
        let interaction = UIContextMenuInteraction(delegate: list)
        let before = list.surface.rowRenders
        let configuration = try #require(try hold(list, interaction, on: id))
        // One pass draws both images as the hold begins, before the press's frame: the hold waits for the GPU once,
        // and alone (drawn at the highlight, behind the press's frame, a loaded host held the hold's main thread
        // 284 ms and the drag failed to lift at fed7918e and 0dc09a45).
        #expect(list.surface.rowRenders == before + 1, "the pressed and the unpressed image are drawn in one pass")
        _ = list.drawWithCommit()
        let highlight = try #require(list.contextMenuInteraction(interaction, configuration: configuration,
                                                                 highlightPreviewForItemWithIdentifier: id as NSString))
        #expect(list.surface.rowRenders == before + 1, "the highlight finds its image drawn")
        let pressedBytes = bytes((highlight.view as? UIImageView)?.image)

        // The lift lets the press go; no frame is drawn before the preview is asked for again.
        list.onMenuHold?(nil)
        #expect(list.engine.pressedID == nil)
        let rendered = list.surface.rowRenders
        let lifted = try #require(list.contextMenuInteraction(interaction, configuration: configuration,
                                                              dismissalPreviewForItemWithIdentifier: id as NSString))
        #expect(list.surface.rowRenders == rendered, "the unpressed image was drawn as the hold began, not now")
        let liftedBytes = bytes((lifted.view as? UIImageView)?.image)
        #expect(liftedBytes != pressedBytes, "the lift takes the row without its press")
        let unpressed = try #require(list.surface.renderRow(id, display: list.engine.display(id)))
        #expect(liftedBytes == bytes(UIImage(cgImage: unpressed)), "the row as drawn unpressed")
    }

    @Test func rowsDrawnInOnePassAreThePixelsOfAPassEach() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try shown(controller, actions)
        let id = WorkspacesListModel.rowID("o")
        list.engine.setPressed(id)
        let pressed = try #require(list.engine.display(id))
        let plain = try #require(list.engine.display(id, without: .pressed))
        #expect(pressed.key != plain.key)
        let together = try #require(list.surface.renderRows(id, displays: [pressed, plain]))
        #expect(together.count == 2)
        let alonePressed = try #require(list.surface.renderRows(id, displays: [pressed])?.first)
        let alonePlain = try #require(list.surface.renderRows(id, displays: [plain])?.first)
        #expect(together[0].width == alonePressed.width && together[0].height == alonePressed.height)
        #expect(bytes(UIImage(cgImage: together[0])) == bytes(UIImage(cgImage: alonePressed)), "the pressed row's pixels")
        #expect(bytes(UIImage(cgImage: together[1])) == bytes(UIImage(cgImage: alonePlain)), "the unpressed row's pixels")
        #expect(bytes(UIImage(cgImage: together[0])) != bytes(UIImage(cgImage: together[1])))
    }

    @Test func aHeldGroupHeaderKeepsToItsOwnPressAndAHoldsEndLeavesIt() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try shown(controller, actions)
        let interaction = UIContextMenuInteraction(delegate: list)
        try hold(list, interaction, on: "group.g")
        #expect(list.engine.pressedID == nil, "a header's press is its own (`pressed(_:)`), not the hold's")

        #expect(controller.holdPress.rowID == nil)
        // A header's tap press shows; a touch ending lets go only a press the hold made.
        list.onSelect?("group.g")
        #expect(list.engine.pressedID == "group.g")
        controller.holdPress.touchesEnded([], with: UIEvent())
        #expect(list.engine.pressedID == "group.g")
    }

    @Test func aFingerLetGoBeforeTheLiftLetsThePressGo() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try shown(controller, actions)
        let id = WorkspacesListModel.rowID("n")
        let interaction = UIContextMenuInteraction(delegate: list)
        try hold(list, interaction, on: id)
        #expect(list.engine.pressedID == id)
        controller.holdPress.touchesEnded([], with: UIEvent())
        #expect(list.engine.pressedID == nil, "the finger let go: the press goes, as the UIKit row button's")
        #expect(list.drawWithCommit())
        #expect(!drawnPressed(list, id))

        try hold(list, interaction, on: id)
        controller.holdPress.touchesCancelled([], with: UIEvent())
        #expect(list.engine.pressedID == nil, "the touch taken (a scroll, the system): the press goes")
    }
}
#endif
