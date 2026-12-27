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
        var actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        // The owner's answer, as the app gives it: rows lift, nothing else does.
        actions.canDrag = { _, item in if case .row = item { true } else { false } }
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
        // The UIKit list's lift plays the system's tap alone: no second one of the list's own.
        #expect(list.liftFeedback == nil, "a lift plays no tap beyond the system's, as the UIKit list's")
        #expect(interactions.contains { $0 is UIContextMenuInteraction }, "the menu beside it")
        // No gesture of the list's own lifts a row any more.
        #expect(!(list.scrollView.gestureRecognizers ?? []).contains { $0 is UILongPressGestureRecognizer && $0.delegate === list })

        let rows = list.engine.drawnRows
        let row = try #require(rows.first { $0.id == WorkspacesListModel.rowID("w2") })
        let point = CGPoint(x: row.frame.midX, y: row.frame.midY)
        let title = try #require(rows.first { $0.id == "title.recent" })
        #expect(list.systemDragRow(at: CGPoint(x: title.frame.midX, y: title.frame.midY)) == nil, "a title does not lift")
        list.dragEnabled = false
        #expect(list.systemDragRow(at: point) == nil)
        list.dragEnabled = true

        // The system asks as the finger rests, then the session lifts the row. The ask takes nothing: when it was
        // the owner's `listCanDrag`, which takes the lift, the lift that followed was refused and no row lifted
        // (the parity UI test at 0351d178: no gesture moved a row).
        #expect(list.systemDragRow(at: point) == row.id)
        #expect(list.systemDragRow(at: point) == row.id, "asking again still finds it")
        #expect(list.engine.beginDrag(rowID: row.id, at: point), "the lift after the ask")
        #expect(list.engine.draggedRowID == row.id)
        list.engine.endDrag(drop: false)

        // The engine's lifted row takes over as the system's lift starts, not when the session begins after it: in
        // between nothing stood under the finger (the autoscroll clip at c761c8b7: the card gone about 100 ms).
        let session = FakeDragSession(at: list, point: point)
        let items = list.dragInteraction(drag, itemsForBeginning: session)
        #expect(items.count == 1)
        #expect(!list.engine.isDragging, "asking for items lifts nothing")
        let lift = FakeDragAnimator()
        list.dragInteraction(drag, willAnimateLiftWith: lift, session: session)
        #expect(list.engine.draggedRowID == row.id, "lifted as the system's lift starts")
        list.dragInteraction(drag, sessionWillBegin: session)
        #expect(list.engine.draggedRowID == row.id, "the session goes on with the same lift")
        list.engine.endDrag(drop: false)
        list.finishSystemDragForTests()
        // A lift let go before any move ends with the animator at its start: the row goes back.
        _ = list.dragInteraction(drag, itemsForBeginning: session)
        let cancelled = FakeDragAnimator()
        list.dragInteraction(drag, willAnimateLiftWith: cancelled, session: session)
        #expect(list.engine.isDragging)
        cancelled.finish(at: .start)
        #expect(!list.engine.isDragging, "a cancelled lift puts the row back")
    }

    /// A long press that opens the row menu lifts no row: the system's lift is the menu's too. Taken as the drag's lift,
    /// the row's slot showed it at the drag source's 0.5 under the menu for as long as the menu showed (the rename clip
    /// at f6e38116), where the UICollectionView's slot is empty. A move then begins the session, which lifts it.
    @Test func aLiftUnderTheRowMenuLeavesTheSlotEmptyUntilTheSessionBegins() throws {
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
        var actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        actions.canDrag = { _, item in if case .row = item { true } else { false } }
        controller.update(model: WorkspacesApplyPerFrameTests.model(6, version: 1), actions: actions, animated: false,
                          membershipKey: 0)
        view.layoutIfNeeded()
        for _ in 0..<5 { turn() }
        let list = try #require(controller.list)
        // The menu's preview with its image at once (a held row's images land later: `WorkspacesMetalHoldPressTests`).
        list.drawsRowImagesAtOnce()
        let drag = try #require(list.scrollView.interactions.compactMap { $0 as? UIDragInteraction }.first)
        let id = WorkspacesListModel.rowID("w1")
        let row = try #require(list.engine.drawnRows.first { $0.id == id })
        func slot() -> ListVisibleRow? {
            list.engine.frame(at: CACurrentMediaTime()).rows.first { $0.id == id && $0.index != nil && !$0.isLifted }
        }
        let session = FakeDragSession(at: list, point: CGPoint(x: row.frame.midX, y: row.frame.midY))
        #expect(list.dragInteraction(drag, itemsForBeginning: session).count == 1)
        // The menu's preview lifts the row, in the system's own container in the window, and the menu shows.
        let menu = UIContextMenuInteraction(delegate: list)
        let configuration = UIContextMenuConfiguration(identifier: id as NSString, previewProvider: nil, actionProvider: nil)
        let highlight = try #require(list.contextMenuInteraction(menu, configuration: configuration,
                                                                 highlightPreviewForItemWithIdentifier: id as NSString))
        let container = UIView(frame: window.bounds)
        window.addSubview(container)
        defer { container.removeFromSuperview() }
        container.addSubview(highlight.view)
        list.contextMenuInteraction(menu, willDisplayMenuFor: configuration, animator: nil)
        // The drag interaction's lift, which the menu's lift is.
        let lift = FakeDragAnimator()
        list.dragInteraction(drag, willAnimateLiftWith: lift, session: session)
        #expect(!list.engine.isDragging, "the menu's lift lifts no row")
        #expect(controller.rowDrag == nil, "and holds no models")
        #expect(slot()?.opacity == 0, "its slot is empty under the menu, as the collection view's")
        lift.finish(at: .end)
        #expect(slot()?.opacity == 0, "still empty with the menu up")
        // A move begins the session: the row lifts then, its slot dimmed as before.
        list.dragInteraction(drag, sessionWillBegin: session)
        #expect(list.engine.draggedRowID == id)
        #expect(slot()?.opacity == 0.5, "the drag source's slot, as before")
        list.engine.endDrag(drop: false)
        list.finishSystemDragForTests()
    }

    /// Out of the row menu the drag hands over in one commit, as the UICollectionView's: the slot the menu's preview
    /// cleared shows the drag source dimmed in the frame drawn as the session begins, and the lift takes the image the
    /// menu's preview drew rather than drawing the row again. At 9a515e4d the slot stood empty for 35 ms under the
    /// moving card, and the drag stalled 70 ms, as the lift drew and read back the row on the main thread.
    @Test func outOfTheMenuTheSlotDimsInTheCommitTheSessionBeginsIn() throws {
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
        var actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        actions.canDrag = { _, item in if case .row = item { true } else { false } }
        controller.update(model: WorkspacesApplyPerFrameTests.model(6, version: 1), actions: actions, animated: false,
                          membershipKey: 0)
        view.layoutIfNeeded()
        for _ in 0..<5 { turn() }
        let list = try #require(controller.list)
        // The menu's preview with its image at once (a held row's images land later: `WorkspacesMetalHoldPressTests`).
        list.drawsRowImagesAtOnce()
        let drag = try #require(list.scrollView.interactions.compactMap { $0 as? UIDragInteraction }.first)
        let id = WorkspacesListModel.rowID("w1")
        let row = try #require(list.engine.drawnRows.first { $0.id == id })
        func drawn() -> ListVisibleRow? {
            list.engine.lastFrame.rows.first { $0.id == id && $0.index != nil && !$0.isLifted }
        }
        let session = FakeDragSession(at: list, point: CGPoint(x: row.frame.midX, y: row.frame.midY))
        let item = try #require(list.dragInteraction(drag, itemsForBeginning: session).first)
        let menu = UIContextMenuInteraction(delegate: list)
        let configuration = UIContextMenuConfiguration(identifier: id as NSString, previewProvider: nil, actionProvider: nil)
        let highlight = try #require(list.contextMenuInteraction(menu, configuration: configuration,
                                                                 highlightPreviewForItemWithIdentifier: id as NSString))
        let container = UIView(frame: window.bounds)
        window.addSubview(container)
        defer { container.removeFromSuperview() }
        container.addSubview(highlight.view)
        list.contextMenuInteraction(menu, willDisplayMenuFor: configuration, animator: nil)
        _ = list.drawWithCommit()
        #expect(drawn()?.opacity == 0, "clear under the menu's preview")

        let lift = try #require(list.dragInteraction(drag, previewForLifting: item, session: session))
        let menuImage = try #require((highlight.view as? UIImageView)?.image?.cgImage)
        #expect((lift.view as? UIImageView)?.image?.cgImage === menuImage, "the lift takes the menu preview's image")
        list.dragInteraction(drag, willAnimateLiftWith: FakeDragAnimator(), session: session)
        list.dragInteraction(drag, sessionWillBegin: session)
        #expect(list.engine.draggedRowID == id)
        #expect(drawn()?.opacity == 0.5, "the frame drawn as the session begins shows the source dimmed, no empty slot")
        list.engine.endDrag(drop: false)
        list.finishSystemDragForTests()
    }

    /// As the menu's last preview goes the row shows in that commit, as the collection view shows the cell its menu
    /// hid. Drawn on the next tick, the slot stood empty for a frame between the preview and the row (the pin clip at
    /// 9a515e4d, the menu's Pin Workspace).
    @Test func theRowShowsInTheCommitItsMenusLastPreviewGoesIn() throws {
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
        controller.update(model: WorkspacesApplyPerFrameTests.model(6, version: 1), actions: actions, animated: false,
                          membershipKey: 0)
        view.layoutIfNeeded()
        for _ in 0..<5 { turn() }
        let list = try #require(controller.list)
        // The menu's preview with its image at once (a held row's images land later: `WorkspacesMetalHoldPressTests`).
        list.drawsRowImagesAtOnce()
        let id = WorkspacesListModel.rowID("w2")
        func drawn() -> ListVisibleRow? {
            list.engine.lastFrame.rows.first { $0.id == id && $0.index != nil && !$0.isLifted }
        }
        let menu = UIContextMenuInteraction(delegate: list)
        let configuration = UIContextMenuConfiguration(identifier: id as NSString, previewProvider: nil, actionProvider: nil)
        let highlight = try #require(list.contextMenuInteraction(menu, configuration: configuration,
                                                                 highlightPreviewForItemWithIdentifier: id as NSString))
        let container = UIView(frame: window.bounds)
        window.addSubview(container)
        defer { container.removeFromSuperview() }
        container.addSubview(highlight.view)
        list.contextMenuInteraction(menu, willDisplayMenuFor: configuration, animator: nil)
        #expect(drawn()?.opacity == 0, "clear under its menu's preview")
        list.contextMenuInteraction(menu, willEndFor: configuration, animator: nil)
        #expect(drawn()?.opacity == 0, "still clear while the preview shows")
        highlight.view.removeFromSuperview()
        #expect(drawn()?.opacity == 1, "shown in the frame drawn as the last preview goes, not a tick later")
    }

    /// The system draws the lifted row: its preview is the row as drawn, at its slot, rounded 12 pt on the system
    /// background (the UIKit list's parameters); the engine draws no lifted row; after a drop the preview flies into
    /// the row's new slot and the row there is clear until it lands. Drawn by the engine on the main thread, the lifted
    /// row stood still whenever the main thread was held mid-drag (the parity clips at d6ef20ba and 6816e940).
    @Test func theSystemDrawsTheLiftedRowAndLandsItInItsSlot() throws {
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
        var actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        actions.canDrag = { _, item in if case .row = item { true } else { false } }
        controller.update(model: WorkspacesApplyPerFrameTests.model(6, version: 1), actions: actions, animated: false,
                          membershipKey: 0)
        view.layoutIfNeeded()
        for _ in 0..<5 { turn() }
        let list = try #require(controller.list)
        #expect(list.engine.dragPreviewIsSystems)
        let drag = try #require(list.scrollView.interactions.compactMap { $0 as? UIDragInteraction }.first)
        let dropping = try #require(list.scrollView.interactions.compactMap { $0 as? UIDropInteraction }.first)
        let id = WorkspacesListModel.rowID("w1")
        let row = try #require(list.engine.drawnRows.first { $0.id == id })
        let below = try #require(list.engine.drawnRows.first { $0.id == WorkspacesListModel.rowID("w4") })
        func drawn() -> ListVisibleRow? {
            list.engine.frame(at: CACurrentMediaTime()).rows.first { $0.id == id && $0.index != nil && !$0.isLifted }
        }

        let session = FakeDragSession(at: list, point: CGPoint(x: row.frame.midX, y: row.frame.midY))
        let item = try #require(list.dragInteraction(drag, itemsForBeginning: session).first)
        let lift = try #require(list.dragInteraction(drag, previewForLifting: item, session: session))
        let scale = window.screen.scale
        let cell = Self.onPixels(row.frame, scale)
        #expect(lift.view.bounds.size == cell.size, "the row's own size")
        #expect(lift.target.container === list)
        #expect(lift.target.center == CGPoint(x: cell.midX, y: cell.midY), "lifted from its slot")
        #expect(lift.parameters.visiblePath?.bounds == CGRect(origin: .zero, size: cell.size))
        #expect(list.dragInteraction(drag, prefersFullSizePreviewsFor: session), "full size the whole drag, as a collection view's")
        list.dragInteraction(drag, willAnimateLiftWith: FakeDragAnimator(), session: session)
        #expect(list.engine.draggedRowID == id)
        #expect(!list.engine.frame(at: CACurrentMediaTime()).rows.contains { $0.isLifted }, "no lifted row of the engine's")

        _ = list.engine.moveDrag(to: CGPoint(x: row.frame.midX, y: below.frame.maxY - 4))
        turn()
        #expect(controller.rowDrag?.gap != nil)
        list.dropInteraction(dropping, performDrop: FakeDropSession(drag: session))
        #expect(!list.engine.isDragging)
        let slot = try #require(list.engine.index(of: id).flatMap { list.engine.slotFrame($0) })
        #expect(slot.minY > row.frame.minY, "the row moved down")
        let landing = try #require(list.dropInteraction(dropping, previewForDropping: item, withDefault: lift))
        let into = Self.onPixels(slot, scale)
        #expect(landing.target.center == CGPoint(x: into.midX, y: into.midY), "the preview flies into the new slot")
        let landed = FakeDragAnimator()
        list.dropInteraction(dropping, item: item, willAnimateDropWith: landed)
        landed.animate()
        #expect(drawn()?.opacity == 0, "clear under the flying preview")
        // UIKit ends the drag session as the preview starts to fly; the row stays clear until the preview lands (the
        // within-group parity clip at 5811d8fd: the row stood in its slot under the translucent card two frames on).
        list.dragInteraction(drag, session: session, didEndWith: .move)
        #expect(drawn()?.opacity == 0, "still clear once the session ended under the flying preview")
        landed.finish(at: .end)
        #expect(drawn()?.opacity == 1, "shown once the preview landed")
        #expect(list.engine.previewedRows.isEmpty)
        list.dropInteraction(dropping, concludeDrop: FakeDropSession(drag: session))
        #expect(drawn()?.opacity == 1, "the drop's conclusion after the landing changes nothing")
        #expect(list.engine.previewedRows.isEmpty)
    }

    /// From a drop until its preview starts to fly the list keeps the frame it shows, and draws its moved rows in the
    /// commit the preview starts in: the system takes its drag card away a refresh before its drop preview shows, and
    /// the rows moved at the drop showed the new slot empty with no card for that refresh (within-group at fd79f5a4,
    /// fin23). The drop's conclusion ends the hold when no animator starts, and so does a drop no preview flies to.
    @Test func aDropsRowsMoveInTheCommitItsPreviewStartsIn() throws {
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
        var actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        actions.canDrag = { _, item in if case .row = item { true } else { false } }
        controller.update(model: WorkspacesApplyPerFrameTests.model(6, version: 1), actions: actions, animated: false,
                          membershipKey: 0)
        view.layoutIfNeeded()
        for _ in 0..<5 { turn() }
        let list = try #require(controller.list)
        let drag = try #require(list.scrollView.interactions.compactMap { $0 as? UIDragInteraction }.first)
        let dropping = try #require(list.scrollView.interactions.compactMap { $0 as? UIDropInteraction }.first)
        let id = WorkspacesListModel.rowID("w1")
        let below = WorkspacesListModel.rowID("w4")
        func shownTop(_ row: String) -> CGFloat? {
            list.engine.lastFrame.rows.first { $0.id == row && $0.index != nil && !$0.isLifted }?.frame.minY
        }
        var version = 1
        var before: CGFloat = 0
        func drop(_ finish: (UIDragItem, UITargetedDragPreview, FakeDragSession) throws -> Void) throws {
            version += 1
            controller.update(model: WorkspacesApplyPerFrameTests.model(6, version: version), actions: actions,
                              animated: false, membershipKey: 0)
            for _ in 0..<3 { turn() }
            let row = try #require(list.engine.drawnRows.first { $0.id == id })
            let target = try #require(list.engine.drawnRows.first { $0.id == below })
            let session = FakeDragSession(at: list, point: CGPoint(x: row.frame.midX, y: row.frame.midY))
            let item = try #require(list.dragInteraction(drag, itemsForBeginning: session).first)
            let lift = try #require(list.dragInteraction(drag, previewForLifting: item, session: session))
            list.dragInteraction(drag, willAnimateLiftWith: FakeDragAnimator(), session: session)
            _ = list.engine.moveDrag(to: CGPoint(x: row.frame.midX, y: target.frame.maxY - 4))
            turn()
            _ = list.drawWithCommit()
            before = try #require(shownTop(below))
            let slotBefore = try #require(list.engine.index(of: below).flatMap { list.engine.slotFrame($0) }).minY
            list.dropInteraction(dropping, performDrop: FakeDropSession(drag: session))
            #expect(list.holdsFrameForDrop)
            turn()
            #expect(!list.drawWithCommit(), "nothing new is drawn before the drop preview flies")
            #expect(shownTop(below) == before, "the rows stay as the drag showed them")
            let held = list.surface.frameSerial
            try finish(item, lift, session)
            #expect(!list.holdsFrameForDrop)
            #expect(list.surface.frameSerial > held, "the frame with the moved rows drawn as the hold ends")
            let slotAfter = try #require(list.engine.index(of: below).flatMap { list.engine.slotFrame($0) }).minY
            #expect(slotAfter <= slotBefore, "the rows move up for the dropped row, or stay where the drag already moved them")
            list.dropInteraction(dropping, concludeDrop: FakeDropSession(drag: session))
            for _ in 0..<3 { turn() }
        }

        // The drop preview starts to fly: the moved rows are drawn in its commit, the row clear under the preview.
        try drop { item, lift, session in
            _ = try #require(list.dropInteraction(dropping, previewForDropping: item, withDefault: lift))
            #expect(list.holdsFrameForDrop, "asked for its preview, the drop has not flown yet")
            let landed = FakeDragAnimator()
            list.dropInteraction(dropping, item: item, willAnimateDropWith: landed)
            #expect(list.holdsFrameForDrop, "held until the preview's flight starts, in the animator's own block")
            #expect(shownTop(below) == before)
            landed.animate()
            #expect(list.engine.lastFrame.rows.first { $0.id == id && $0.index != nil }?.opacity == 0)
            list.dragInteraction(drag, session: session, didEndWith: .move)
            landed.finish(at: .end)
        }
        // No animator: the drop's conclusion ends the hold.
        try drop { _, _, session in
            list.dragInteraction(drag, session: session, didEndWith: .move)
            #expect(list.holdsFrameForDrop, "the session's end alone, with a drop performed, keeps it")
            list.dropInteraction(dropping, concludeDrop: FakeDropSession(drag: session))
        }
    }

    /// A drop whose preview no animator lands (the system's own ending) still shows its row: UIKit concludes every
    /// performed drop once its animation is over, after the drag session ended.
    @Test func aDropNoAnimatorLandsShowsItsRowAtItsConclusion() throws {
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
        var actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        actions.canDrag = { _, item in if case .row = item { true } else { false } }
        controller.update(model: WorkspacesApplyPerFrameTests.model(6, version: 1), actions: actions, animated: false,
                          membershipKey: 0)
        view.layoutIfNeeded()
        for _ in 0..<5 { turn() }
        let list = try #require(controller.list)
        let drag = try #require(list.scrollView.interactions.compactMap { $0 as? UIDragInteraction }.first)
        let dropping = try #require(list.scrollView.interactions.compactMap { $0 as? UIDropInteraction }.first)
        let id = WorkspacesListModel.rowID("w1")
        let row = try #require(list.engine.drawnRows.first { $0.id == id })
        let below = try #require(list.engine.drawnRows.first { $0.id == WorkspacesListModel.rowID("w4") })
        func drawn() -> ListVisibleRow? {
            list.engine.frame(at: CACurrentMediaTime()).rows.first { $0.id == id && $0.index != nil && !$0.isLifted }
        }
        let session = FakeDragSession(at: list, point: CGPoint(x: row.frame.midX, y: row.frame.midY))
        let item = try #require(list.dragInteraction(drag, itemsForBeginning: session).first)
        _ = try #require(list.dragInteraction(drag, previewForLifting: item, session: session))
        list.dragInteraction(drag, willAnimateLiftWith: FakeDragAnimator(), session: session)
        _ = list.engine.moveDrag(to: CGPoint(x: row.frame.midX, y: below.frame.maxY - 4))
        turn()
        list.dropInteraction(dropping, performDrop: FakeDropSession(drag: session))
        list.dragInteraction(drag, session: session, didEndWith: .move)
        #expect(drawn()?.opacity == 0, "clear while the drop's animation runs")
        list.dropInteraction(dropping, concludeDrop: FakeDropSession(drag: session))
        #expect(drawn()?.opacity == 1, "shown at the drop's conclusion")
        #expect(list.engine.previewedRows.isEmpty)
    }

    /// A collection view lays its cells on the screen's pixels, so the preview it lifts has crisp edges. The Metal
    /// list placed its preview at the row's unrounded slot: with a slot between pixels the card's top drew between
    /// two pixel rows, a blended row one pixel under the UIKit list's edge, for the whole drag (the
    /// into-group parity clip at 5811d8fd, 53 frames flagged against the UIKit list's 6).
    @Test func aLiftedRowsPreviewSitsOnThePixelsOfItsSlot() throws {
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
        var actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        actions.canDrag = { _, item in if case .row = item { true } else { false } }
        controller.update(model: WorkspacesApplyPerFrameTests.model(6, version: 1), actions: actions, animated: false,
                          membershipKey: 0)
        view.layoutIfNeeded()
        for _ in 0..<5 { turn() }
        let list = try #require(controller.list)
        let scale = window.screen.scale
        let drag = try #require(list.scrollView.interactions.compactMap { $0 as? UIDragInteraction }.first)
        let id = WorkspacesListModel.rowID("w2")
        let row = try #require(list.engine.frame(at: CACurrentMediaTime()).rows.first { $0.id == id && $0.index != nil })
        func onPixel(_ value: CGFloat) -> Bool { abs((value * scale).rounded() - value * scale) < 0.001 }

        let session = FakeDragSession(at: list, point: CGPoint(x: row.frame.midX, y: row.frame.midY))
        let item = try #require(list.dragInteraction(drag, itemsForBeginning: session).first)
        let lift = try #require(list.dragInteraction(drag, previewForLifting: item, session: session))
        let cell = MetalListView.pixelRect(row.frame, scale: scale)
        #expect(lift.target.center == CGPoint(x: cell.midX, y: cell.midY), "the slot on pixels is where it lifts from")
        #expect(lift.view.bounds.size == cell.size)
        let top = lift.target.center.y - lift.view.bounds.height / 2
        let bottom = lift.target.center.y + lift.view.bounds.height / 2
        #expect(onPixel(top) && onPixel(bottom), "the card's edges on pixels: \(top), \(bottom)")
        let back = try #require(list.dragInteraction(drag, previewForCancelling: item, withDefault: lift))
        #expect(onPixel(back.target.center.y - lift.view.bounds.height / 2), "it goes back onto the same pixels")
    }

    /// A slot between pixels (a list scrolled by a fraction, a row of a fractional height) becomes the cell a collection
    /// view would lay out: each edge on the nearest pixel.
    @Test func aSlotBetweenPixelsTakesItsNearestPixels() {
        let slot = CGRect(x: 0.1, y: 184.5, width: 401.8, height: 64.4)
        let cell = MetalListView.pixelRect(slot, scale: 3)
        #expect(cell.minY == (184.5 * 3).rounded() / 3)
        #expect(cell.maxY == (248.9 * 3).rounded() / 3)
        #expect(cell.minX == 0 && cell.maxX == 402)
        for edge in [cell.minY, cell.maxY] {
            #expect(abs((edge * 3).rounded() - edge * 3) < 0.000_1, "\(edge) on a pixel")
        }
        #expect(abs(cell.minY - slot.minY) <= 0.5 / 3 && abs(cell.maxY - slot.maxY) <= 0.5 / 3)
        let kept = MetalListView.pixelRect(CGRect(x: 0, y: 554.0 / 3, width: 402, height: 64), scale: 3)
        #expect(abs(kept.minY - 554.0 / 3) < 0.000_1 && abs(kept.height - 64) < 0.000_1, "a slot on pixels stays")
    }

    static func onPixels(_ rect: CGRect, _ scale: CGFloat) -> CGRect {
        func pixel(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        let minX = pixel(rect.minX), minY = pixel(rect.minY)
        return CGRect(x: minX, y: minY, width: pixel(rect.maxX) - minX, height: pixel(rect.maxY) - minY)
    }

    /// A late display-link tick scrolls a drag one frame's worth, not the whole wait's (d6ef20ba: a 158 ms hold as the
    /// autoscroll began, then a 98 pt jump, 164 pt in all where the UIKit list scrolled 74).
    @Test func aLateTickAutoscrollsOneFrame() {
        let frame = 1.0 / 60
        #expect(MetalListView.autoscrollSeconds(dt: frame, refreshInterval: frame) == frame)
        #expect(MetalListView.autoscrollSeconds(dt: 0.05, refreshInterval: frame) == frame)
        #expect(MetalListView.autoscrollSeconds(dt: 0.004, refreshInterval: frame) == 0.004)
        #expect(MetalListView.autoscrollSeconds(dt: 0.008, refreshInterval: 1.0 / 120) == 0.008)
        #expect(MetalListView.autoscrollSeconds(dt: 0.02, refreshInterval: 0) == 0.02, "before the first tick")
    }
}

/// A drag session at one point of `view`.
@MainActor private final class FakeDragSession: NSObject, UIDragSession {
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

/// A drop of `drag`'s item on the list.
@MainActor private final class FakeDropSession: NSObject, UIDropSession {
    let drag: FakeDragSession
    init(drag: FakeDragSession) { self.drag = drag }
    var localDragSession: (any UIDragSession)? { drag }
    var progressIndicatorStyle: UIDropSessionProgressIndicatorStyle = .none
    nonisolated var progress: Progress { Progress() }
    var items: [UIDragItem] { drag.items }
    var allowsMoveOperation: Bool { true }
    var isRestrictedToDraggingApplication: Bool { true }
    func location(in view: UIView) -> CGPoint { drag.location(in: view) }
    func hasItemsConforming(toTypeIdentifiers typeIdentifiers: [String]) -> Bool { false }
    func canLoadObjects(ofClass aClass: any NSItemProviderReading.Type) -> Bool { false }
    func loadObjects(ofClass aClass: any NSItemProviderReading.Type,
                     completion: @escaping ([any NSItemProviderReading]) -> Void) -> Progress { Progress() }
}

/// The lift's animator: its completions run when the test says where it ended.
@MainActor private final class FakeDragAnimator: NSObject, UIDragAnimating {
    private var completions: [(UIViewAnimatingPosition) -> Void] = []
    private var animations: [() -> Void] = []
    func addAnimations(_ animations: @escaping () -> Void) { self.animations.append(animations) }
    /// The animations start, as UIKit runs them in the transaction the drop's preview starts to fly in.
    func animate() { animations.forEach { $0() } }
    func addCompletion(_ completion: @escaping (UIViewAnimatingPosition) -> Void) { completions.append(completion) }
    func finish(at position: UIViewAnimatingPosition) { completions.forEach { $0(position) } }
}
#endif
