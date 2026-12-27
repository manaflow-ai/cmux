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

    /// The list shown; `atOnce`: row images drawn as they are asked for (`drawsRowImagesAtOnce`), else as the app draws
    /// them, landing later.
    private func shown(_ controller: WorkspacesMetalController, _ actions: WorkspacesCollectionActions,
                       atOnce: Bool = true) throws -> MetalListView {
        controller.update(model: grouped(), actions: actions, animated: false, membershipKey: 0)
        let list = try #require(controller.list)
        if atOnce { list.drawsRowImagesAtOnce() }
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

    /// The press is on before the menu is built: built first, the press showed 212 to 307 ms after the touch where the
    /// UIKit row's showed at 172 to 180 ms (the parity run at cb11ff54). A header's tap fill still showing goes as the
    /// hold's press takes over.
    @Test func aHeldRowsPressComesBeforeItsMenuIsBuilt() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try shown(controller, actions)
        let id = WorkspacesListModel.rowID("o")
        let build = try #require(list.contextMenu)
        var pressedAtBuild: String?? = .none
        list.contextMenu = { [weak list] row in
            pressedAtBuild = .some(list?.engine.pressedID)
            return build(row)
        }
        // A header's tap fill, waiting for its fold.
        controller.showTapPress("group.g")
        #expect(list.engine.pressedID == "group.g")
        let interaction = UIContextMenuInteraction(delegate: list)
        try #require(try hold(list, interaction, on: id), "the row has its menu")
        #expect(pressedAtBuild == .some(id), "the press is on as the menu is built")
        #expect(list.engine.pressedID == id, "and stays on after it: the menu's building keeps the hold's press")
        #expect(controller.holdPress.rowID == id)
    }

    /// The press shows as the scroll view's touch delay passes (it hands the touch's begin over then, as to a
    /// UICollectionView cell) and the menu's ask that follows keeps it. Waiting for the ask, the Metal row's press showed
    /// 178 to 358 ms after the touch where the UIKit row's showed at 160 to 182 ms (the parity runs at 87b4d8a9).
    @Test func aHeldRowsPressShowsAsTheTouchDelayPasses() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try shown(controller, actions)
        let id = WorkspacesListModel.rowID("o")
        let row = try #require(list.engine.lastFrame.rows.first { $0.id == id && $0.index != nil })
        let centre = CGPoint(x: row.frame.midX, y: row.frame.midY)
        // No touch down (a tap's begin handed over as it ended): no press.
        list.touchDelayPassed(at: centre)
        #expect(list.engine.pressedID == nil, "no finger holds the row")

        controller.holdPress.touchesBegan([], with: UIEvent())
        list.touchDelayPassed(at: centre)
        #expect(list.engine.pressedID == id, "the press shows as the delay passes, before the menu's ask")
        #expect(controller.holdPress.rowID == id)
        let interaction = UIContextMenuInteraction(delegate: list)
        try #require(try hold(list, interaction, on: id), "the row has its menu")
        #expect(list.engine.pressedID == id, "the menu's ask keeps the press")
        #expect(controller.holdPress.rowID == id)
        controller.holdPress.touchesEnded([], with: UIEvent())
        #expect(list.engine.pressedID == nil, "the finger let go lets it go")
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

    /// The app's own drawer: the hold's main thread starts the images' pass and does not wait for it; the highlight
    /// preview is clear, the row drawn under it, until the images land, then shows the pressed row and the row clears.
    @Test func aHeldRowsImagesLandWithoutTheHoldWaitingForTheGPU() async throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try shown(controller, actions, atOnce: false)
        let id = WorkspacesListModel.rowID("o")
        let interaction = UIContextMenuInteraction(delegate: list)
        let waited = list.surface.rowRenders
        let started = list.surface.rowRendersLater
        var landed: CheckedContinuation<Void, Never>?
        var arrived = false
        list.rowImageDrawer = { [weak list] id, displays, done in
            list?.surface.renderRowsLater(id, displays: displays) { images in
                done(images)
                arrived = true
                landed?.resume()
                landed = nil
            } ?? false
        }
        let configuration = try #require(try hold(list, interaction, on: id))
        #expect(list.surface.rowRenders == waited, "no pass the hold waits for")
        #expect(list.surface.rowRendersLater == started + 1, "one pass started for both images")
        let highlight = try #require(list.contextMenuInteraction(interaction, configuration: configuration,
                                                                 highlightPreviewForItemWithIdentifier: id as NSString))
        let preview = try #require(highlight.view as? UIImageView)
        if !arrived {
            #expect(preview.image == nil, "the row as the screen shows it stands in until its image is drawn")
            window.addSubview(preview)
            #expect(!list.engine.previewedRows.contains(id), "the list draws the row under it meanwhile")
            await withCheckedContinuation { landed = $0 }
        } else {
            window.addSubview(preview)
        }
        defer { preview.removeFromSuperview() }
        #expect(list.engine.previewedRows.contains(id), "the image drawn, the row under it clears")
        _ = list.drawWithCommit()
        let pressed = try #require(list.surface.renderRow(id))
        #expect(bytes(preview.image) == bytes(UIImage(cgImage: pressed)), "the pressed row as drawn")
        #expect(preview.backgroundColor == .systemBackground)
    }

    /// A pass that cannot start (no GPU slot) is asked again when a slot frees, from the completion of the frame that
    /// held it: no timer.
    @Test func aPassThatCannotStartStartsWhenAGPUSlotFrees() async throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try shown(controller, actions, atOnce: false)
        let id = WorkspacesListModel.rowID("o")
        var asks = 0
        var askedAgain: CheckedContinuation<Void, Never>?
        list.rowImageDrawer = { [weak list] id, displays, done in
            asks += 1
            guard asks > 1 else { return false }
            done(list?.surface.renderRows(id, displays: displays))
            askedAgain?.resume()
            askedAgain = nil
            return true
        }
        try hold(list, UIContextMenuInteraction(delegate: list), on: id)
        #expect(asks == 1, "the first ask could not start")
        await withCheckedContinuation { askedAgain = $0 }
        #expect(asks == 2, "asked again once a slot was free")
    }

    /// The images held back (an injected drawer that has not finished): the hold still lifts the row and still shows
    /// the menu, neither waiting for them.
    @Test func withItsImagesHeldBackTheHoldStillLiftsAndShowsTheMenu() throws {
        let (window, controller, base) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        var actions = base
        // Rows may lift (the app's list lets them; without it no row is draggable and the lift below finds none).
        actions.canDrag = { _, item in if case .row = item { true } else { false } }
        let list = try shown(controller, actions, atOnce: false)
        var held: [(displays: [ListRowDisplay], done: ([CGImage]?) -> Void)] = []
        list.rowImageDrawer = { _, displays, done in
            held.append((displays, done))
            return true
        }
        let id = WorkspacesListModel.rowID("o")
        let interaction = UIContextMenuInteraction(delegate: list)
        let waited = list.surface.rowRenders
        let configuration = try #require(try hold(list, interaction, on: id), "the menu is there for the hold")
        #expect(held.count == 1, "the images asked for, not drawn")
        #expect(list.engine.pressedID == id)

        // The menu: its highlight preview comes at once, clear, and the menu shows over the row the list still draws.
        let highlight = try #require(list.contextMenuInteraction(interaction, configuration: configuration,
                                                                 highlightPreviewForItemWithIdentifier: id as NSString))
        let preview = try #require(highlight.view as? UIImageView)
        #expect(preview.image == nil)
        window.addSubview(preview)
        defer { preview.removeFromSuperview() }
        list.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: nil)
        #expect(list.engine.pressedID == nil, "the menu showing lets the press go")
        #expect(!list.engine.previewedRows.contains(id), "the row stays drawn: its preview has no image yet")
        #expect(list.surface.rowRenders == waited, "the hold and the menu waited for no pass")

        // The lift: it begins and takes a preview, drawn now (the lift has begun; no finger waits on the images).
        let row = try #require(list.engine.lastFrame.rows.first { $0.id == id && $0.index != nil })
        let drag = UIDragInteraction(delegate: list)
        let session = HoldFakeDragSession(at: list, point: CGPoint(x: row.frame.midX, y: row.frame.midY))
        let item = try #require(list.dragInteraction(drag, itemsForBeginning: session).first, "the row lifts")
        #expect(list.dragInteraction(drag, previewForLifting: item, session: session) != nil, "with its preview")

        // The held images land after all: the menu's preview takes the pressed one and the row under it clears.
        let first = try #require(held.first)
        first.done(list.surface.renderRows(id, displays: first.displays))
        #expect(preview.image != nil, "the preview shows its image once drawn")
        #expect(list.engine.previewedRows.contains(id))
        list.dragInteraction(drag, session: session, didEndWith: .cancel)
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
extension MetalListView {
    /// Row images drawn as they are asked for, waiting for the GPU (tests that read the images at once).
    func drawsRowImagesAtOnce() {
        rowImageDrawer = { [weak self] id, displays, done in
            done(self?.surface.renderRows(id, displays: displays))
            return true
        }
    }
}

/// A drag session at one point of `view`.
@MainActor private final class HoldFakeDragSession: NSObject, UIDragSession {
    let view: UIView
    let point: CGPoint
    init(at view: UIView, point: CGPoint) { self.view = view; self.point = point }
    var localContext: Any?
    var items: [UIDragItem] = []
    var allowsMoveOperation: Bool { true }
    var isRestrictedToDraggingApplication: Bool { true }
    func location(in view: UIView) -> CGPoint { self.view.convert(point, to: view) }
    func hasItemsConforming(toTypeIdentifiers typeIdentifiers: [String]) -> Bool { false }
    func canLoadObjects(ofClass aClass: any NSItemProviderReading.Type) -> Bool { false }
}
#endif
