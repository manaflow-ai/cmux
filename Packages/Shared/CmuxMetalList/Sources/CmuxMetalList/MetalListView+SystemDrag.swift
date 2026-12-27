// The iPhone list's drag through the system's drag and drop, as UICollectionView lifts a cell: a long press shows
// the row menu's preview, and moving then lifts the row (the menu closes); a move before the menu scrolls.
#if os(iOS)
import CmuxMetalListCore
import UIKit

/// The list's own long press lifted a row on a move between 0.3 s and the menu (0.5 s); once the menu's preview
/// showed, the menu took the touch and the row neither lifted nor stayed in a menu. The UICollectionView list lifts on
/// a move after the preview, so the same hold-then-move did nothing on this list (WorkspacesMetalParityUITests,
/// 2026-12-22). A UIDragInteraction beside the menu's interaction makes the system decide as it does for the
/// collection view. The system draws the lifted row (its targeted preview: the row as drawn, as the collection view's
/// preview of its cell), which the render server moves, and flies it into its slot on a drop; the engine draws the
/// rows, the dimmed source, the line and the header's tint, and scrolls (`ListLayoutEngine.dragPreviewIsSystems`).
extension MetalListView: UIDragInteractionDelegate, UIDropInteractionDelegate {
    func installSystemDrag() {
        engine.dragPreviewIsSystems = true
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
        // The lift: the held row's press goes now, a turn before the drag takes the row's image (`rowImage`).
        onMenuHold?(nil)
        let point = session.location(in: self)
        guard let id = systemDragRow(at: point) else { return [] }
        let item = UIDragItem(itemProvider: NSItemProvider())
        item.localObject = id
        systemDragStart = (id, point)
        return [item]
    }

    /// The row as drawn, at its slot: the system lifts it and moves it with the finger, in the render server, as
    /// the collection view lifts its cell's preview. Drawn by the engine on the main thread, the lifted row stood
    /// still whenever the main thread was held: about 100 ms, a frame, then about 140 ms, mid-drag, in a different
    /// clip each run (d6ef20ba, 6816e940), where the UIKit list's preview went on.
    public func dragInteraction(_ interaction: UIDragInteraction, previewForLifting item: UIDragItem,
                                session: UIDragSession) -> UITargetedDragPreview? {
        guard let id = item.localObject as? String, let preview = rowPreview(id) else { return nil }
        return UITargetedDragPreview(view: preview.view, parameters: Self.rowPreviewParameters(preview.view.bounds),
                                     target: UIDragPreviewTarget(container: self, center: preview.center))
    }

    /// Let go off the list or at no place: the preview flies back to the row's slot as it is now (an autoscroll
    /// moved it), as the collection view's goes back to its cell; off screen, the system's own ending.
    public func dragInteraction(_ interaction: UIDragInteraction, previewForCancelling item: UIDragItem,
                                withDefault defaultPreview: UITargetedDragPreview) -> UITargetedDragPreview? {
        guard let id = item.localObject as? String, let center = slotCenter(id) else { return nil }
        return defaultPreview.retargetedPreview(with: UIDragPreviewTarget(container: self, center: center))
    }

    /// The row drawn now, in a view its size, and its slot's centre in this view, both on the screen's pixels.
    /// The image the hold drew (`+HoldImages`); if it has not landed, the row as the screen shows it (`liveRowView`, no
    /// GPU wait); only off screen is it drawn here, waiting. A lift that drew its image waited on the main thread as the
    /// card began to move, where the drag's 27-28 ms drops sat (the parity runs at 68255119).
    func rowPreview(_ id: String) -> (view: UIView, center: CGPoint)? {
        guard let row = engine.lastFrame.rows.first(where: { $0.id == id && $0.index != nil }),
              let display = previewDisplay(id) else { return nil }
        let frame = pixelRect(row.frame)
        if let image = cachedRowImage(id, display.key) {
            surface.onTimed?("lift drawn", CACurrentMediaTime(), 0)
            let view = UIImageView(image: UIImage(cgImage: image, scale: surface.scale, orientation: .up))
            view.frame = CGRect(origin: .zero, size: frame.size)
            for overlay in previewOverlays?(row) ?? [] { view.addSubview(overlay) }
            return (view, CGPoint(x: frame.midX, y: frame.midY))
        }
        if let standIn = liveRowView(row) {
            surface.onTimed?("lift stand-in", CACurrentMediaTime(), 0)
            let view = UIView(frame: CGRect(origin: .zero, size: frame.size))
            view.addSubview(standIn)
            return (view, CGPoint(x: frame.midX, y: frame.midY))
        }
        guard let image = rowImage(id) else { return nil }
        let view = UIImageView(image: UIImage(cgImage: image, scale: surface.scale, orientation: .up))
        view.frame = CGRect(origin: .zero, size: frame.size)
        for overlay in previewOverlays?(row) ?? [] { view.addSubview(overlay) }
        return (view, CGPoint(x: frame.midX, y: frame.midY))
    }

    /// `rect` with each edge on the nearest pixel of the screen, as a collection view lays out its cells. A preview
    /// placed at a row's unrounded slot drew its edges between pixels: the into-group parity clip at 5811d8fd shows
    /// the lifted card's top a blended pixel row, one pixel under the UIKit list's crisp edge, the whole drag.
    func pixelRect(_ rect: CGRect) -> CGRect { Self.pixelRect(rect, scale: surface.scale) }

    public static func pixelRect(_ rect: CGRect, scale: CGFloat) -> CGRect {
        let scale = max(1, scale)
        func pixel(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        let minX = pixel(rect.minX), minY = pixel(rect.minY)
        return CGRect(x: minX, y: minY, width: pixel(rect.maxX) - minX, height: pixel(rect.maxY) - minY)
    }

    /// The UIKit list's preview parameters (`dragPreviewParametersForItemAt`): the cell's bounds rounded 12 pt, on the
    /// system background.
    static func rowPreviewParameters(_ bounds: CGRect) -> UIDragPreviewParameters {
        let parameters = UIDragPreviewParameters()
        parameters.visiblePath = UIBezierPath(roundedRect: bounds, cornerRadius: 12)
        parameters.backgroundColor = .systemBackground
        return parameters
    }

    /// The centre of row `id`'s slot in this view while any of it is on screen.
    func slotCenter(_ id: String) -> CGPoint? {
        guard let index = engine.index(of: id), let slot = engine.slotFrame(index),
              slot.maxY > 0, slot.minY < bounds.height else { return nil }
        let frame = pixelRect(slot)
        return CGPoint(x: frame.midX, y: frame.midY)
    }

    /// The system lifts the row (its preview is empty): the engine's lifted row takes over from the menu's preview
    /// in this turn. Begun at `sessionWillBegin`, after the lift, nothing stood under the finger between the menu
    /// preview going and the session beginning (the autoscroll clip at c761c8b7: the card gone about 100 ms, then
    /// shown a finger's move away; the UIKit list's cell went on at once).
    ///
    /// The system's lift is the row menu's too: under its menu's preview, or its menu, the row is the menu's, and the
    /// drag lifts it when a move begins the session (`sessionWillBegin`). Lifted here, the drag source showed in its
    /// slot at `dragSourceOpacity` under the menu for as long as the menu showed (the rename clip at f6e38116: the
    /// row's time and the end of its line beside the platter at half contrast; at d6ef20ba the engine's lifted card),
    /// where the collection view's slot is empty, and the owner held its models from that lift (`listCanDrag`). Since
    /// the system draws the lifted row (`dragPreviewIsSystems`), nothing is missing under the finger until then.
    public func dragInteraction(_ interaction: UIDragInteraction, willAnimateLiftWith animator: any UIDragAnimating,
                                session: UIDragSession) {
        if let id = systemDragStart?.rowID, menuPreviewsShown[id] != nil || menusShown.contains(id) { return }
        beginSystemDrag(at: session.location(in: self))
        animator.addCompletion { [weak self] position in
            // A lift let go before any move: no session began, and the row goes back.
            guard let self, position == .start, self.engine.isDragging, self.systemDragStart != nil else { return }
            self.engine.endDrag(drop: false)
            self.finishSystemDrag()
        }
    }

    public func dragInteraction(_ interaction: UIDragInteraction, sessionWillBegin session: UIDragSession) {
        holdsFrameForDrop = false
        beginSystemDrag(at: session.location(in: self))
    }

    /// The engine's lift of the system drag's row, once (the lift or the session, whichever comes first).
    func beginSystemDrag(at point: CGPoint) {
        touch()
        guard let start = systemDragStart else { return }
        if engine.isDragging {
            engine.moveDrag(to: point)
        } else if engine.beginDrag(rowID: start.rowID, at: start.point, alreadyLifted: true) {
            // The menu's preview lifted the row in place before the move began the session: it shows lifted at once,
            // its slot dimmed in this commit, as the system's card begins to move. Left to the next tick, the slot
            // the menu's preview had cleared stood empty under the moving card (the parity run at 9a515e4d).
            engine.moveDrag(to: point)
            liftFeedback?()
            if drawWithCommit() { return }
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

    /// The lifted row stays its own size for the whole drag, as a collection view's reorder preview. Otherwise the
    /// system shrinks a preview this wide once the drag moves: at c1820c53 the row went to a third of its width as the
    /// drag began, and a group header's into tint showed round it.
    public func dragInteraction(_ interaction: UIDragInteraction, prefersFullSizePreviewsFor session: UIDragSession)
        -> Bool { true }

    public func dragInteraction(_ interaction: UIDragInteraction, session: UIDragSession,
                                didEndWith operation: UIDropOperation) {
        // A drop elsewhere, or none: the row goes back.
        if engine.isDragging { engine.endDrag(drop: false) }
        // A drop on the list lands when its preview does (the drop animator's completion, or `concludeDrop`): the
        // session ends as the preview starts to fly, and the row shown here stood in its new slot under the
        // translucent flying card (the within-group parity clip at 5811d8fd, from two frames after the drop), where
        // the collection view keeps the dropped cell hidden until its preview lands.
        if operation == .cancel || droppingRow == nil {
            endDropFrameHold()
            droppedRowLanded()
        }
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
        if let id = engine.draggedRowID {
            // The frame shown stays until the drop preview starts to fly (`+DropHold`).
            holdsFrameForDrop = true
            ListTimelineProbe.log?("DROP list=metal t=\(CACurrentMediaTime())")
            // Clear in its slot until the system's preview lands there, as the collection view keeps the dropped
            // cell hidden under its drop preview.
            if droppingRow == nil { menuPreview(of: id, shown: true) }
            droppingRow = id
            engine.endDrag(drop: true)
        }
        finishSystemDrag()
    }

    /// The preview flies into the row's slot after the drop (`toItemAt`), or shrinks into the box inside the header of
    /// the folded group it went into (`intoItemAt:rect:`, the box `landDroppedRow` gave), as the UIKit list's.
    public func dropInteraction(_ interaction: UIDropInteraction, previewForDropping item: UIDragItem,
                                withDefault defaultPreview: UITargetedDragPreview) -> UITargetedDragPreview? {
        guard let id = item.localObject as? String else {
            endDropFrameHold()
            return nil
        }
        if let landing = engine.droppedLanding, landing.rowID == id, let index = engine.index(of: landing.into),
           let slot = engine.slotFrame(index) {
            let box = pixelRect(slot.insetBy(dx: landing.insetX, dy: landing.insetY))
            let size = defaultPreview.size
            let fit = min(box.width / max(1, size.width), box.height / max(1, size.height), 1)
            let target = UIDragPreviewTarget(container: self, center: CGPoint(x: box.midX, y: box.midY),
                                             transform: CGAffineTransform(scaleX: fit, y: fit))
            return defaultPreview.retargetedPreview(with: target)
        }
        guard let center = slotCenter(id) else {
            endDropFrameHold()
            return nil
        }
        return defaultPreview.retargetedPreview(with: UIDragPreviewTarget(container: self, center: center))
    }

    public func dropInteraction(_ interaction: UIDropInteraction, item: UIDragItem,
                                willAnimateDropWith animator: any UIDragAnimating) {
        ListTimelineProbe.log?("DROP-ANIM list=metal t=\(CACurrentMediaTime())")
        // The moved rows draw in the transaction the preview's flight starts in, not this one: drawn here, they showed
        // a capture before the preview did, with the lifted card already gone (the within-group clip at bc5623db,
        // 6.7 ms with neither card nor preview over the dropped row's clear slot). Nothing of the list animates there.
        animator.addAnimations { [weak self] in UIView.performWithoutAnimation { self?.endDropFrameHold() } }
        animator.addCompletion { [weak self] _ in
            self?.endDropFrameHold()
            self?.droppedRowLanded()
        }
    }

    /// The drop's animation is over (UIKit's last word on a drop, after any preview landed): the row shows if no
    /// animator completion showed it already.
    public func dropInteraction(_ interaction: UIDropInteraction, concludeDrop session: UIDropSession) {
        endDropFrameHold()
        droppedRowLanded()
    }

    /// The system's drop preview landed (or the drag ended with no drop on the list): the dropped row shows in its slot.
    func droppedRowLanded() {
        guard let id = droppingRow else { return }
        ListTimelineProbe.log?("DROP-LANDED list=metal t=\(CACurrentMediaTime())")
        droppingRow = nil
        menuPreview(of: id, shown: false)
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
