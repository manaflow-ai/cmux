import AppKit
import CmuxNextDesign

/// How a tile, header or app section enters a section block in an animated change (a workspace or group pinned into
/// Pinned, an item added to Home's band): at its slot at once, fading in on `fadeIn` (ease-out, 120 ms at the fast
/// speed); the tiles already there move along the list on `.move`. The one definition for every pin of a sidebar
/// row (`SidebarRegionView.place`), so pinning a workspace, a group or a top item looks the same, and for the list's
/// side of an unpin (`SidebarPinMove`): the unpinned row stands at its slot and fades in on the same ease-out.
///
/// Lawrence 2026-12-01 ("pin animation is bad, esp how it goes from right to left like the pin icon"): a new tile's
/// frame was written inside the region's `.move` spring, where AppKit turns implicit animation on, so the tile grew
/// out of the block's top-left corner, (0, 0, 0, 0), across the row and down into its slot (d642f5ccb58c; the
/// `new` exemption of b219f6d12d85 still wrote it inside the spring). Under Reduce Motion, or with sidebar motion
/// off, the tile shows at once with no fade (DESIGN P6, as `RowMotion.run`).
@MainActor
enum SidebarRegionEnterMotion {
    /// The fade an entering view rides; ``enter(_:at:animated:)``'s only animation.
    static let fade: MotionFade = .fadeIn
    /// The layer key of that fade (a test reads it).
    static let opacityKey = "opacity"

    /// Puts `view` at `frame` with no geometry animation, whatever animation group is open, and, when `animated`,
    /// fades it in on ``fade``. Returns the fade it added, if any.
    @discardableResult
    static func enter(_ view: NSView, at frame: CGRect, animated: Bool) -> CAAnimation? {
        Motion.withoutAnimation { view.frame = frame }
        // A view shown again (an app section's mount) keeps no move an earlier change left on its layer.
        for key in ["position", "bounds"] { view.layer?.removeAnimation(forKey: key) }
        guard animated, let layer = view.layer, Motion.sidebar.animatesMovement(in: view.window) else {
            view.layer?.removeAnimation(forKey: opacityKey)
            return nil
        }
        return Motion.sidebar.set(layer, opacityKey, to: Float(1), fade: fade, from: Float(0))
    }
}
