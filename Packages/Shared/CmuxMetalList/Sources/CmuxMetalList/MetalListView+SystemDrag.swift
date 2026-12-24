// The iPhone list's drag through the system's drag and drop, as UICollectionView lifts a cell: a long press shows
// the row menu's preview, and moving then lifts the row (the menu closes); a move before the menu scrolls.
#if os(iOS)
import CmuxMetalListCore
import UIKit

/// The list's own long press lifted a row on a move between 0.3 s and the menu (0.5 s); once the menu's preview
/// showed, the menu took the touch and the row neither lifted nor stayed in a menu. The UICollectionView list lifts on
/// a move after the preview, so the same hold-then-move did nothing on this list (WorkspacesMetalParityUITests,
/// 2026-12-22). A UIDragInteraction beside the menu's interaction makes the system decide as it does for the
/// collection view. The engine still draws the lifted row and the gaps (the system's preview is empty) and drops it.
extension MetalListView: UIDragInteractionDelegate, UIDropInteractionDelegate {
    func installSystemDrag() {
        let drag = UIDragInteraction(delegate: self)
        // Off on iPhone unless asked for.
        drag.isEnabled = true
        scrollView.addInteraction(drag)
        scrollView.addInteraction(UIDropInteraction(delegate: self))
    }

    /// The row a system drag would lift at `point` (this view's coordinates), if it may be lifted. Only asks
    /// (`listMayDrag`): the lift itself is `beginDrag`'s, as the session begins, and a host that takes the lift in
    /// `listCanDrag` refused that second ask, so no row lifted (WorkspacesMetalParityUITests at 0351d178).
    public func systemDragRow(at point: CGPoint) -> String? {
        guard dragEnabled, !engine.isDragging, let visible = engine.row(at: point), let row = visible.row else { return nil }
        let may = engine.dragDelegate.map { $0.listMayDrag(row) } ?? row.isDraggable
        return may ? row.id : nil
    }

    // MARK: Drag

    public func dragInteraction(_ interaction: UIDragInteraction,
                                itemsForBeginning session: UIDragSession) -> [UIDragItem] {
        let point = session.location(in: self)
        guard let id = systemDragRow(at: point) else { return [] }
        let item = UIDragItem(itemProvider: NSItemProvider())
        item.localObject = id
        systemDragStart = (id, point)
        return [item]
    }

    /// Nothing of the system's: the engine draws the lifted row under the finger.
    public func dragInteraction(_ interaction: UIDragInteraction, previewForLifting item: UIDragItem,
                                session: UIDragSession) -> UITargetedDragPreview? {
        let empty = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        empty.backgroundColor = .clear
        let parameters = UIDragPreviewParameters()
        parameters.backgroundColor = .clear
        let center = session.location(in: self)
        return UITargetedDragPreview(view: empty, parameters: parameters,
                                     target: UIDragPreviewTarget(container: self, center: center))
    }

    /// The system lifts the row (its preview is empty): the engine's lifted row takes over from the menu's preview
    /// in this turn. Begun at `sessionWillBegin`, after the lift, nothing stood under the finger between the menu
    /// preview going and the session beginning (the autoscroll clip at c761c8b7: the card gone about 100 ms, then
    /// shown a finger's move away; the UIKit list's cell went on at once).
    public func dragInteraction(_ interaction: UIDragInteraction, willAnimateLiftWith animator: any UIDragAnimating,
                                session: UIDragSession) {
        beginSystemDrag(at: session.location(in: self))
        animator.addCompletion { [weak self] position in
            // A lift let go before any move: no session began, and the row goes back.
            guard let self, position == .start, self.engine.isDragging, self.systemDragStart != nil else { return }
            self.engine.endDrag(drop: false)
            self.finishSystemDrag()
        }
    }

    public func dragInteraction(_ interaction: UIDragInteraction, sessionWillBegin session: UIDragSession) {
        beginSystemDrag(at: session.location(in: self))
    }

    /// The engine's lift of the system drag's row, once (the lift or the session, whichever comes first).
    func beginSystemDrag(at point: CGPoint) {
        touch()
        guard let start = systemDragStart else { return }
        if engine.isDragging {
            engine.moveDrag(to: point)
        } else if engine.beginDrag(rowID: start.rowID, at: start.point, alreadyLifted: true) {
            // The menu's preview lifted the row in place before the move began the session: it shows lifted at once.
            engine.moveDrag(to: point)
            liftFeedback?()
        }
        startLink()
    }

    /// The finger anywhere: off the list (`dropInteraction(_:sessionDidExit:)`) the lifted row follows it.
    public func dragInteraction(_ interaction: UIDragInteraction, sessionDidMove session: UIDragSession) {
        guard engine.isDragging, engine.dragIsOutside else { return }
        touch()
        engine.moveDragOutside(to: session.location(in: self))
        startLink()
    }

    public func dragInteraction(_ interaction: UIDragInteraction, sessionAllowsMoveOperation session: UIDragSession)
        -> Bool { true }

    public func dragInteraction(_ interaction: UIDragInteraction, sessionIsRestrictedToDraggingApplication
                                session: UIDragSession) -> Bool { true }

    public func dragInteraction(_ interaction: UIDragInteraction, session: UIDragSession,
                                didEndWith operation: UIDropOperation) {
        // A drop elsewhere, or none: the row goes back.
        if engine.isDragging { engine.endDrag(drop: false) }
        finishSystemDrag()
    }

    // MARK: Drop

    public func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
        session.localDragSession != nil && engine.isDragging
    }

    public func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession)
        -> UIDropProposal {
        guard session.localDragSession != nil, engine.isDragging else { return UIDropProposal(operation: .cancel) }
        touch()
        engine.moveDrag(to: session.location(in: self))
        startLink()
        return UIDropProposal(operation: .move)
    }

    /// Over a view laid on the list (the composer, a bar) the session leaves it, as it leaves a collection view: no
    /// place and no autoscroll until it is back (`sessionDidUpdate`).
    public func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: UIDropSession) {
        guard engine.isDragging else { return }
        touch()
        engine.dragExited()
        engine.moveDragOutside(to: session.location(in: self))
        startLink()
    }

    public func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
        touch()
        if engine.isDragging { engine.endDrag(drop: true) }
        finishSystemDrag()
    }

    /// No drop animation of the system's: the engine settles the row.
    public func dropInteraction(_ interaction: UIDropInteraction, previewForDropping item: UIDragItem,
                                withDefault defaultPreview: UITargetedDragPreview) -> UITargetedDragPreview? {
        nil
    }

    func finishSystemDrag() {
        systemDragStart = nil
        syncScrollView()
        startLink()
    }

    /// Tests: a system drag the test ended itself, cleared as the system's end clears it.
    public func finishSystemDragForTests() { finishSystemDrag() }
}
#endif
