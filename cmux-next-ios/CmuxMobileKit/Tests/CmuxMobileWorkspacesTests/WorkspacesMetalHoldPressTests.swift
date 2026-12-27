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
        #expect(drawnPressed(list, id), "drawn in the hold's turn with the press fill, as the UIKit row under a held finger")
        // The highlight preview is the row as the list draws it now: pressed, as the UIKit list's live cell.
        let highlight = try #require(list.contextMenuInteraction(interaction, configuration: configuration,
                                                                 highlightPreviewForItemWithIdentifier: id as NSString))
        let pressed = try #require(list.surface.renderRow(id))
        #expect(bytes((highlight.view as? UIImageView)?.image) == bytes(UIImage(cgImage: pressed)))

        list.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: nil)
        #expect(list.engine.pressedID == nil, "the menu showing lets the press go")
    }

    /// The hold's ask builds no menu: the menu is built as it opens (never, for a drag), as the UIKit list builds its
    /// own. Built in the ask, it held the main thread 19 to 158 ms as the hold began, the press drawing after it: 200 to
    /// 358 ms after the touch where the UIKit row's showed at 160 to 183 ms (the parity runs at 87b4d8a9 and db0d55c8,
    /// and a probe run at db0d logging the ask and the build). A header's tap fill still showing goes as the hold's press
    /// takes over.
    @Test func aHeldRowsMenuIsBuiltAsItOpensNotAsTheHoldBegins() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try shown(controller, actions)
        let id = WorkspacesListModel.rowID("o")
        let build = try #require(list.contextMenu)
        var builds = 0
        list.contextMenu = { row in
            builds += 1
            return build(row)
        }
        // A header's tap fill, waiting for its fold.
        controller.showTapPress("group.g")
        #expect(list.engine.pressedID == "group.g")
        let interaction = UIContextMenuInteraction(delegate: list)
        let configuration = try #require(try hold(list, interaction, on: id), "the row offers its menu")
        #expect(builds == 0, "the hold's ask builds no menu")
        #expect(configuration.identifier as? NSString == id as NSString)
        #expect(list.engine.pressedID == id, "the hold's press is on")
        #expect(controller.holdPress.rowID == id)
        #expect(drawnPressed(list, id), "and drawn in the hold's turn, with no menu built")
        // The menu, built as it opens, from the list as it is then.
        #expect(build(id) != nil, "the row has a menu to build")
        // A group header offers its menu too, as the UIKit list's does.
        #expect(try hold(list, interaction, on: "group.g") != nil)
        #expect(builds == 0)
    }

    @Test func theLiftTakesTheRowUnpressedFromTheImageDrawnAsTheHoldBegan() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try shown(controller, actions)
        let id = WorkspacesListModel.rowID("o")
        let interaction = UIContextMenuInteraction(delegate: list)
        let before = list.surface.rowRenders
        let configuration = try #require(try hold(list, interaction, on: id))
        // One pass draws both images as the hold begins, just after the press's frame: never waited for (drawn at the
        // highlight and waited for, behind the press's frame, a loaded host held the hold's main thread 284 ms and the
        // drag failed to lift at fed7918e and 0dc09a45).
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

    /// A held row a live update removes takes its lifted preview and its menu with it: the interaction ends as the row
    /// goes, its press goes, and the release opens nothing. The menu interaction kept the removed row's card until the
    /// finger let go (about 1.2 s after the ask in the hold probe at fd79f5a4), where the UIKit list's card went after
    /// 0.55 s and left its slot empty for 0.5 s. A row that stays, or a touch that has ended, is left alone.
    @Test func aHeldRowRemovedByALiveUpdateEndsItsMenuAsItGoes() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try shown(controller, actions)
        let id = WorkspacesListModel.rowID("o")
        let other = WorkspacesListModel.rowID("n")
        var ended: [String] = []
        list.menuOfGoneRowEnded = { ended.append($0) }
        var selected: [String] = []
        list.onSelect = { selected.append($0) }
        let interaction = UIContextMenuInteraction(delegate: list)
        func without(_ removed: String) -> WorkspacesListModel {
            var model = grouped()
            model.sections = model.sections.map { ListSectionIDs(id: $0.id, items: $0.items.filter { $0 != removed }) }
            model.items[removed] = nil
            model.version = 2
            return model
        }

        // Another row goes: the held one stays held.
        list.touchBegan()
        _ = try #require(try hold(list, interaction, on: id))
        controller.update(model: without(other), actions: actions, animated: true, membershipKey: 0)
        controller.applyPending()
        #expect(ended.isEmpty)
        #expect(list.engine.pressedID == id)

        // The held row goes mid-hold: the interaction ends, the press goes, the release opens nothing.
        controller.update(model: without(id), actions: actions, animated: true, membershipKey: 0)
        controller.applyPending()
        #expect(ended == [id])
        #expect(list.engine.pressedID == nil)
        let next = try #require(list.engine.lastFrame.rows.first { $0.index != nil && $0.id != "group.g" })
        list.tapEnded(at: CGPoint(x: next.frame.midX, y: next.frame.midY))
        #expect(selected.isEmpty, "the release of a hold whose row went opens no other row")

        // The next touch is a tap again; a touch that ended leaves no held row behind.
        controller.update(model: grouped(), actions: actions, animated: false, membershipKey: 0)
        controller.applyPending()
        list.touchBegan()
        let row = try #require(list.engine.lastFrame.rows.first { $0.id == id && $0.index != nil })
        list.tapEnded(at: CGPoint(x: row.frame.midX, y: row.frame.midY))
        #expect(selected == [id])
        controller.update(model: without(id), actions: actions, animated: true, membershipKey: 0)
        controller.applyPending()
        #expect(ended == [id], "no hold, nothing to end")

        // Its menu showing: the menu is dismissed as the row goes.
        controller.update(model: grouped(), actions: actions, animated: false, membershipKey: 0)
        controller.applyPending()
        list.touchBegan()
        let configuration = try #require(try hold(list, interaction, on: id))
        list.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: nil)
        let recognizers = NSObject()
        defer { withExtendedLifetime(recognizers) {} }
        list.menuRecognizer(ObjectIdentifier(recognizers), changedTo: .began)
        list.menuRecognizer(ObjectIdentifier(recognizers), changedTo: .ended)
        controller.update(model: without(id), actions: actions, animated: true, membershipKey: 0)
        controller.applyPending()
        #expect(ended == [id, id], "the shown menu of a row that went is dismissed")
    }

    /// A finger that stays on a row for the scroll view's touch delay shows the row's press then, drawn in that turn,
    /// as the UIKit list's cell highlights when its scroll view hands it the delayed touch: the menu's ask comes 8 to
    /// 25 ms later, and the Metal gray showed 2 to 39 ms after the UIKit row's in every drag and menu clip at fd79f5a4.
    /// The ask keeps the press and the hold goes on as before; a header gets none, and a finger let go lets it go.
    @Test func aFingerHeldForTheTouchDelayShowsThePressBeforeTheMenuAsks() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try shown(controller, actions)
        let id = WorkspacesListModel.rowID("n")
        func point(_ id: String) throws -> CGPoint {
            let row = try #require(list.engine.lastFrame.rows.first { $0.id == id && $0.index != nil })
            return list.scrollView.convert(CGPoint(x: row.frame.midX, y: row.frame.midY), from: list)
        }

        controller.pressDue(at: try point(id))
        #expect(controller.holdPress.rowID == id)
        #expect(list.engine.pressedID == id)
        #expect(drawnPressed(list, id), "drawn in the touch delay's own turn, ahead of the menu's ask")
        let interaction = UIContextMenuInteraction(delegate: list)
        let configuration = try #require(try hold(list, interaction, on: id), "the row still has its menu")
        #expect(list.engine.pressedID == id, "the ask keeps the press")
        #expect(drawnPressed(list, id))
        list.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: nil)
        #expect(list.engine.pressedID == nil, "the menu showing lets the press go, as before")
        controller.holdPress.touchesEnded([], with: UIEvent())

        controller.pressDue(at: try point("group.g"))
        #expect(list.engine.pressedID == nil, "a header's press is its own (`pressed(_:)`)")
        #expect(controller.holdPress.rowID == nil)
        controller.holdPress.touchesEnded([], with: UIEvent())

        controller.pressDue(at: try point(id))
        #expect(list.engine.pressedID == id)
        controller.holdPress.touchesEnded([], with: UIEvent())
        #expect(list.engine.pressedID == nil, "a finger let go before the ask lets the press go")
        #expect(list.drawWithCommit())
        #expect(!drawnPressed(list, id))
    }

    /// The press is due at the touch's own time plus the scroll view's delay, however late the event reached the app,
    /// and is off once the finger moves past a long press's allowance (a scroll or a drag).
    @Test func theTouchDelaysPressIsTimedFromTheTouchAndOffOnceTheFingerMoves() {
        #expect(abs(WorkspacesMetalHoldPress.delay(touchedAt: 10, now: 10.01) - 0.14) < 1e-9)
        #expect(abs(WorkspacesMetalHoldPress.delay(touchedAt: 10, now: 10.06) - 0.09) < 1e-9)
        #expect(WorkspacesMetalHoldPress.delay(touchedAt: 10, now: 10.2) == 0)
        #expect(WorkspacesMetalHoldPress.stillPressing(from: .zero, to: CGPoint(x: 6, y: 8)))
        #expect(!WorkspacesMetalHoldPress.stillPressing(from: .zero, to: CGPoint(x: 6, y: 8.1)))
    }

    /// The row's images start drawing once the finger has stayed past a tap's length, and the pressed one stands over
    /// the row in the press's commit until the frame with the press is presented: a drawable reaches the screen a
    /// refresh after a Core Animation change when its GPU work runs past the refresh's deadline. Same pixels as the
    /// frame; the stand-in sits under the scroll view, under the host's live views.
    /// The press shows in a commit of its own, as a cell's highlight does: the pressed image goes up over the page's
    /// backdrop and is flushed, and the press's frame (presented with its transaction, which waits for the GPU) takes
    /// it down in that same transaction. In p1c the image went up in the frame's own transaction and waited with it.
    @Test func thePressedImageGoesUpInItsOwnCommitAndDownWithThePressFrame() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try shown(controller, actions)
        let id = WorkspacesListModel.rowID("n")
        let row = try #require(list.engine.lastFrame.rows.first { $0.id == id && $0.index != nil })
        let point = list.scrollView.convert(CGPoint(x: row.frame.midX, y: row.frame.midY), from: list)

        controller.prepareDue(at: point)
        let pressedKey = try #require(list.engine.display(id, with: .pressed)).key
        let pressed = try #require(list.cachedRowImage(id, pressedKey), "drawn as the finger stayed")
        #expect(list.pressImageLayer == nil, "nothing shows before the press is due")

        // Up on its own: the list's pressed row over the colour behind the list, where the row is.
        #expect(list.standInPressImage(id, backdrop: .red))
        let stand = try #require(list.pressImageLayer)
        #expect((stand.contents as! CGImage) === pressed)
        #expect(stand.backgroundColor == UIColor.red.cgColor)
        #expect(stand.frame == MetalListView.pixelRect(row.frame, scale: list.surface.scale))
        #expect(stand.superlayer === list.layer)
        // The press's frame takes it down in its own turn: no frame shows both, and none shows neither.
        let serial = list.surface.frameSerial
        controller.pressDue(at: point)
        #expect(list.engine.pressedID == id)
        #expect(list.surface.frameSerial > serial, "the press drew in its turn")
        #expect(list.pressImageLayer == nil, "down with the frame that shows the press")
        #expect(stand.superlayer == nil)
        #expect(drawnPressed(list, id))
        controller.holdPress.touchesEnded([], with: UIEvent())
    }

    /// Let go before any frame showed the press: the stand-in comes down at the next tick, as the row's unpressed frame
    /// is the one shown and is not drawn again.
    @Test func aPressedImageLetGoBeforeItsFrameComesDownAtTheTick() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try shown(controller, actions)
        let id = WorkspacesListModel.rowID("n")
        let row = try #require(list.engine.lastFrame.rows.first { $0.id == id && $0.index != nil })
        let point = list.scrollView.convert(CGPoint(x: row.frame.midX, y: row.frame.midY), from: list)
        controller.prepareDue(at: point)
        #expect(list.standInPressImage(id, backdrop: .red))
        #expect(list.engine.pressedID != id)
        for _ in 0..<50 where list.pressImageLayer != nil { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        #expect(list.pressImageLayer == nil, "an unpressed row's stand-in comes down")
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

    /// A hold whose menu took the touch opens no row at its release, as the UIKit list's: the release presented the
    /// menu (holds of 0.45 to 0.7 s), or settled back one that built nil (its row gone in a live update during the
    /// hold), and the list's tap recognized at the release and opened the workspace (the hold probes at ec2023a6 and
    /// 688e44ee). A release before the menu takes the touch (holds of 0.2 to 0.38 s) opens the row in both lists.
    @Test func aHoldWhoseMenuTookTheTouchOpensNoRowAtItsRelease() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try shown(controller, actions)
        let id = WorkspacesListModel.rowID("o")
        var selected: [String] = []
        list.onSelect = { selected.append($0) }
        let row = try #require(list.engine.lastFrame.rows.first { $0.id == id && $0.index != nil })
        let point = CGPoint(x: row.frame.midX, y: row.frame.midY)
        let interaction = UIContextMenuInteraction(delegate: list)

        // A tap opens the row.
        list.touchBegan()
        list.tapEnded(at: point)
        #expect(selected == [id])

        // A hold whose menu opens: its release opens nothing.
        list.touchBegan()
        _ = try #require(try hold(list, interaction, on: id))
        #expect(list.menuOpens(id) != nil, "the row's menu")
        list.tapEnded(at: point)
        #expect(selected == [id], "the menu opened in this touch")

        // A hold whose menu builds nil as it opens: the preview settles back, and the release opens nothing.
        let build = try #require(list.contextMenu)
        list.contextMenu = { _ in nil }
        list.touchBegan()
        _ = try #require(try hold(list, interaction, on: id))
        #expect(list.menuOpens(id) == nil)
        list.tapEnded(at: point)
        #expect(selected == [id], "a menu with nothing in it opened in this touch too")

        // The next touch is a tap again.
        list.contextMenu = build
        list.touchBegan()
        list.tapEnded(at: point)
        #expect(selected == [id, id])

        // The menu interaction's own recognizers are watched: a continuous one (begun as the menu is asked for, ended
        // with the touch) takes nothing; a discrete one recognizing is the menu taking the touch, before any release.
        #expect(!list.menuRecognizers.isEmpty, "the recognizers the menu's interaction gave the scroll view")
        let recognizers = (NSObject(), NSObject())
        let continuous = ObjectIdentifier(recognizers.0)
        let discrete = ObjectIdentifier(recognizers.1)
        defer { withExtendedLifetime(recognizers) {} }
        list.touchBegan()
        list.menuRecognizer(continuous, changedTo: .began)
        list.menuRecognizer(continuous, changedTo: .ended)
        list.tapEnded(at: point)
        #expect(selected == [id, id, id], "a hold released before the menu took the touch opens the row")
        list.touchBegan()
        list.menuRecognizer(continuous, changedTo: .began)
        list.menuRecognizer(discrete, changedTo: .ended)
        list.tapEnded(at: point)
        #expect(selected == [id, id, id], "the menu took the touch: its release presents the menu, and opens no row")
        list.touchBegan()
        list.tapEnded(at: point)
        #expect(selected == [id, id, id, id])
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
