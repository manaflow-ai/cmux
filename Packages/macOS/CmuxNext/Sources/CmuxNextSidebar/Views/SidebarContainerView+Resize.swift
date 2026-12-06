import AppKit

/// The live resize drag. It moves the width constraint directly on every
/// pointer event, so it never goes through the width animation: a drag is the
/// person's own pacing, and an animation would lag behind the pointer.
extension SidebarContainerView {
    func handleDrag(_ phase: SidebarResizeHandle.Phase) {
        switch phase {
        case .began:
            liveStartWidth = model.drawer.isOpen ? model.drawer.resolvedWidth(baseSidebarWidth: model.width) : model.width
        case let .changed(dx):
            guard !model.isHidden else { return }
            let proposed = liveStartWidth + (side == .left ? dx : -dx)
            if model.drawer.isOpen {
                drawer.handleResizeDrag(proposed: proposed)
            } else if proposed < Self.hideThreshold {
                handle.endDrag(); model.width = liveStartWidth; model.presentation = .hidden
            } else {
                model.width = proposed; panelWidth.constant = model.width + paneReach
                targetWidth = model.width; widthConstraint.constant = model.width
                setClipReach(paneReach, collapsed: false, animated: false)
            }
        case .ended:
            break
        }
    }
}
