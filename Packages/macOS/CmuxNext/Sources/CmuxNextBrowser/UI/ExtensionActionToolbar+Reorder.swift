import AppKit
import CmuxNextDesign

// Drag to reorder the pinned extension buttons (and the CLI's and palette's move): split from
// `ExtensionActionToolbar` to keep it under the god-file budget.
extension ExtensionActionToolbar {
    // MARK: Reordering pinned buttons

    /// The pinned index a drag of `id` by `dx` points at.
    func dragTarget(_ id: String, dx: CGFloat) -> Int? {
        let shown = visibleIDs
        guard let from = shown.firstIndex(of: id) else { return nil }
        let step = OmnibarStyle.buttonSize(scale: OmnibarStyle.scale(of: slot)) + OmnibarStyle.buttonSpacing(scale: OmnibarStyle.scale(of: slot))
        return min(max(from + Int((dx / step).rounded()), 0), shown.count - 1)
    }

    func dragMoved(_ id: String, dx: CGFloat) {
        guard let target = dragTarget(id, dx: dx), let from = visibleIDs.firstIndex(of: id) else { return }
        if dragHaptics.isIdle { dragHaptics.update(from) }
        dragHaptics.update(target)
        let step = OmnibarStyle.buttonSize(scale: OmnibarStyle.scale(of: slot)) + OmnibarStyle.buttonSpacing(scale: OmnibarStyle.scale(of: slot))
        for (index, other) in visibleIDs.enumerated() {
            var shift: CGFloat = 0
            if other == id {
                shift = dx
            } else if from < target, index > from, index <= target {
                shift = -step
            } else if target < from, index >= target, index < from {
                shift = step
            }
            buttons[other]?.layer?.setAffineTransform(CGAffineTransform(translationX: shift, y: 0))
        }
    }

    func dragEnded(_ id: String, dx: CGFloat) {
        let target = dragTarget(id, dx: dx)
        dragHaptics.reset()
        for button in buttons.values { button.layer?.setAffineTransform(.identity) }
        guard let target, target != visibleIDs.firstIndex(of: id) else { return }
        movePinned(id, to: target)
    }

    /// Moves `id` to `index` among the pinned actions (drag, CLI, palette).
    @discardableResult
    func movePinned(_ id: String, to index: Int) -> Bool {
        host?.extensionStore.movePinned(id, to: index) ?? false
    }
}
