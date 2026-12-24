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

/// The lift's animator: its completions run when the test says where it ended.
@MainActor private final class FakeDragAnimator: NSObject, UIDragAnimating {
    private var completions: [(UIViewAnimatingPosition) -> Void] = []
    func addAnimations(_ animations: @escaping () -> Void) {}
    func addCompletion(_ completion: @escaping (UIViewAnimatingPosition) -> Void) { completions.append(completion) }
    func finish(at position: UIViewAnimatingPosition) { completions.forEach { $0(position) } }
}
#endif
