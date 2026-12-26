import AppKit
import CmuxNextCompat
import CmuxNextDesign
import QuartzCore

extension PaletteContentView {
    // MARK: Showing

    /// Shows the panel in the next frame, whole: no fade and no scale (Yab's field opens with no motion; its fade was
    /// removed as slowness). A close that is still drawing ends.
    func animateIn() {
        guard let layer else { return }
        layoutSubtreeIfNeeded()
        resetAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = 1
        layer.sublayerTransform = CATransform3DIdentity
        CATransaction.commit()
    }

    /// Closes in one frame, then calls `completion`.
    func animateOut(completion: @escaping @MainActor () -> Void) {
        resetAnimations()
        completion()
    }

    /// Clears animations so the next open starts clean.
    func resetAnimations() {
        layer?.removeAnimation(forKey: "opacity")
        layer?.removeAnimation(forKey: "sublayerTransform")
    }

    /// Theme colors, again on every theme change (the panel adopts the
    /// scope of the window it opens over).
    func applyColors() {
        performWithTheme {
            glass.applyTheme()
            // The one popup elevation (POLISH: subtle shadows): its own, darker and wider, made the
            // palette heavier than every other popup.
            stage.shadow = PopupStyle.elevation2.shadow()
        }
        if let editor = searchBar.field.currentEditor() as? NSTextView { applyEditorColors(editor) }
    }

    /// Gray selection and caret; the system accent never shows. While the Actions panel is up the caret is the
    /// panel filter's, so the field's own is clear: one caret on screen.
    func applyEditorColors(_ editor: NSTextView) {
        performWithTheme {
            editor.selectedTextAttributes = [.backgroundColor: Palette.selectionFill]
            let caret = model.actionsMenu == nil ? Palette.caret : .clear
            if editor.insertionPointColor != caret { editor.insertionPointColor = caret }
        }
    }

    /// Center of the glass panel in this view's coordinates.
    var panelCenter: CGPoint {
        let margin = PaletteLayout.shadowMargin
        return CGPoint(x: margin + PaletteLayout.width(model.experiments) / 2, y: bounds.height - margin - PaletteLayout.height(model.experiments) / 2)
    }

    /// The panel scaled about its own center (`Motion.scale` accounts for
    /// the backing layer's (0, 0) anchor point).
    func panelScale(_ scale: CGFloat) -> CATransform3D {
        guard let layer else { return CATransform3DIdentity }
        return Motion.scale(scale, about: panelCenter, in: layer)
    }
}
