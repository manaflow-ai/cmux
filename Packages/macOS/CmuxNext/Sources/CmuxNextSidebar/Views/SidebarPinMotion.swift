import AppKit
import CmuxNextDesign
import QuartzCore

/// Shared GPU-only enter/exit motion for sidebar pin icons and their paired title/icon slide.
///
/// Follows the product motion rules, through `Motion.sidebar` (its policy, speed and Reduce Motion):
/// - Transform + opacity only (no layout-property animation).
/// - Never enters from scale 0 (uses 0.84 ↔ 1.0 around the glyph's visual center without mutating `anchorPoint`).
/// - Ease-out fade in (`fadeIn`), a faster fade out (`fadeOut`); the scale and the followers' slide are movement,
///   so under Reduce Motion or speed "off" they do not move and only the opacity crossfade remains.
/// - Interruptible: each change starts from the presentation value; callers check a generation on completion.
@MainActor
enum SidebarPinMotion {
    private static let collapsedScale: CGFloat = 0.84
    private static let opacityKey = "opacity"
    private static let scaleKey = "transform"
    private static let slideKey = "transform.translation.x"

    /// Anchor-point-independent scale centered in `size` (AppKit layers default to anchor `(0, 0)`).
    private static func centeredScale(_ s: CGFloat, in size: CGSize) -> CATransform3D {
        let cx = size.width / 2, cy = size.height / 2
        var t = CATransform3DMakeTranslation(cx, cy, 0)
        t = CATransform3DScale(t, s, s, 1)
        return CATransform3DTranslate(t, -cx, -cy, 0)
    }

    /// Animates a pin icon entering (`0 → targetOpacity`, `0.84 → 1.0`).
    static func enterPin(_ view: NSView, targetOpacity: Float) {
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        let startOpacity = layer.presentation()?.opacity ?? 0
        let fromScale = centeredScale(collapsedScale, in: view.bounds.size)
        Motion.sidebar.transaction(nil) { view.alphaValue = CGFloat(targetOpacity) }
        Motion.sidebar.set(layer, opacityKey, to: targetOpacity, fade: .fadeIn, from: min(startOpacity, targetOpacity * 0.2))
        Motion.sidebar.transaction(nil) { layer.transform = CATransform3DIdentity }
        Motion.sidebar.set(layer, scaleKey, to: NSValue(caTransform3D: CATransform3DIdentity), movementFade: .fadeIn,
                           from: NSValue(caTransform3D: fromScale))
    }

    /// Animates a pin icon exiting (`currentOpacity → 0`, `1.0 → 0.84`), invoking `onComplete`
    /// when the fade finishes (caller checks generation to stay interruptible).
    static func exitPin(_ view: NSView, onComplete: @escaping @MainActor () -> Void) {
        view.wantsLayer = true
        guard let layer = view.layer else {
            onComplete()
            return
        }
        let toScale = centeredScale(collapsedScale, in: view.bounds.size)
        CATransaction.begin()
        CATransaction.setCompletionBlock {
            Task { @MainActor in onComplete() }
        }
        Motion.sidebar.set(layer, opacityKey, to: Float(0), fade: .fadeOut)
        Motion.sidebar.transaction(nil) { view.alphaValue = 0 }
        if Motion.sidebar.set(layer, scaleKey, to: NSValue(caTransform3D: toScale), movementFade: .fadeOut) == nil {
            Motion.sidebar.transaction(nil) { layer.transform = toScale }
        }
        CATransaction.commit()
    }

    /// Animates horizontal followers (title, own icon, subtitle, meta) gliding from `deltaX` to `0`
    /// after their frames have already been placed at the target `x`.
    static func slideFollowers(_ views: [NSView], fromDeltaX deltaX: CGFloat, entering: Bool) {
        guard abs(deltaX) > 0.5 else { return }
        for view in views where !view.isHidden {
            view.wantsLayer = true
            guard let layer = view.layer else { continue }
            Motion.sidebar.set(layer, slideKey, to: CGFloat(0), movementFade: entering ? .fadeIn : .fadeOut, from: deltaX)
        }
    }

    /// Immediately cancels all pin enter/exit/slide animations and restores resting layer state.
    static func reset(pins: [NSView], followers: [NSView], restOpacity: Float = 1) {
        Motion.sidebar.transaction(nil) {
            for view in pins {
                view.alphaValue = CGFloat(restOpacity)
                guard let layer = view.layer else { continue }
                layer.removeAnimation(forKey: opacityKey)
                layer.removeAnimation(forKey: scaleKey)
                layer.transform = CATransform3DIdentity
                layer.opacity = restOpacity
            }
            for view in followers {
                view.layer?.removeAnimation(forKey: slideKey)
            }
        }
    }
}
