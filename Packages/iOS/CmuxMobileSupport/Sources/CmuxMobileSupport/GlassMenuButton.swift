#if os(iOS)
public import UIKit

/// A button that fills a glass circle or capsule and opens a menu: the menu grows out of that
/// shape and closes back into it.
///
/// UIKit morphs a button's menu out of the button's preview and back into it, and a plain button's
/// preview is its bounds on a platter of its own. Under a glass circle that drew a square for as
/// long as the close took (Aziz, 2026-12-04, Chief's header "…": "theres a brief moment where top
/// right more button becomes a square as it morphs back from becoming a menu").
open class GlassMenuButton: UIButton {
    override open func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration
    ) -> UITargetedPreview? {
        glassPreview()
    }

    override open func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration
    ) -> UITargetedPreview? {
        glassPreview()
    }

    /// The button cut to its glass's shape (a capsule of its bounds: a circle when square) on a
    /// clear platter. Nil out of a window, where UIKit fades the menu instead.
    public func glassPreview() -> UITargetedPreview? {
        guard window != nil, !bounds.isEmpty else { return nil }
        let radius = min(bounds.width, bounds.height) / 2
        let shape = UIBezierPath(roundedRect: bounds, byRoundingCorners: .allCorners,
                                 cornerRadii: CGSize(width: radius, height: radius))
        let parameters = UIPreviewParameters()
        parameters.visiblePath = shape
        parameters.shadowPath = shape
        parameters.backgroundColor = .clear
        return UITargetedPreview(view: self, parameters: parameters)
    }
}
#endif
