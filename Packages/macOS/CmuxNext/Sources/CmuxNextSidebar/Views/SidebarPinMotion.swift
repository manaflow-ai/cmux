import AppKit
import CmuxNextDesign
import QuartzCore

/// Shared GPU-only enter/exit motion for sidebar pin icons and their paired title/icon slide.
///
/// Follows the product motion rules:
/// - Transform + opacity only (no layout-property animation).
/// - Never enters from scale 0 (uses 0.84 ↔ 1.0 around the glyph's visual center without mutating `anchorPoint`).
/// - Snappy ease-out enter (180 ms) with faster, quieter exit (130 ms; paired slide 150 ms).
/// - 100% interruptible via generation checks and explicit animation keys; instant under Reduce Motion.
@MainActor
enum SidebarPinMotion {
    private static let enterDuration: CFTimeInterval = 0.18
    private static let exitDuration: CFTimeInterval = 0.13
    private static let slideExitDuration: CFTimeInterval = 0.15
    private static let collapsedScale: CGFloat = 0.84
    private static let easeOut = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)

    private static let opacityKey = "cmux.pin.opacity"
    private static let scaleKey = "cmux.pin.scale"
    private static let slideKey = "cmux.pin.slide"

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
        let toScale = CATransform3DIdentity

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.alphaValue = CGFloat(targetOpacity)
        layer.opacity = targetOpacity
        layer.transform = toScale
        CATransaction.commit()

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = min(startOpacity, targetOpacity * 0.2)
        fade.toValue = targetOpacity
        fade.duration = enterDuration
        fade.timingFunction = easeOut

        let scale = CABasicAnimation(keyPath: "transform")
        scale.fromValue = NSValue(caTransform3D: fromScale)
        scale.toValue = NSValue(caTransform3D: toScale)
        scale.duration = enterDuration
        scale.timingFunction = easeOut

        layer.add(fade, forKey: opacityKey)
        layer.add(scale, forKey: scaleKey)
    }

    /// Animates a pin icon exiting (`currentOpacity → 0`, `1.0 → 0.84`), invoking `onComplete`
    /// when the fade finishes (caller checks generation to stay interruptible).
    static func exitPin(_ view: NSView, onComplete: @escaping @MainActor () -> Void) {
        view.wantsLayer = true
        guard let layer = view.layer else {
            onComplete()
            return
        }
        let startOpacity = layer.presentation()?.opacity ?? layer.opacity
        let fromScale = layer.presentation()?.transform ?? CATransform3DIdentity
        let toScale = centeredScale(collapsedScale, in: view.bounds.size)

        CATransaction.begin()
        CATransaction.setCompletionBlock {
            Task { @MainActor in onComplete() }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.alphaValue = 0
        layer.opacity = 0
        layer.transform = toScale
        CATransaction.commit()

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = startOpacity
        fade.toValue = Float(0)
        fade.duration = exitDuration
        fade.timingFunction = easeOut

        let scale = CABasicAnimation(keyPath: "transform")
        scale.fromValue = NSValue(caTransform3D: fromScale)
        scale.toValue = NSValue(caTransform3D: toScale)
        scale.duration = exitDuration
        scale.timingFunction = easeOut

        layer.add(fade, forKey: opacityKey)
        layer.add(scale, forKey: scaleKey)
        CATransaction.commit()
    }

    /// Animates horizontal followers (title, own icon, subtitle, meta) gliding from `deltaX` to `0`
    /// after their frames have already been placed at the target `x`.
    static func slideFollowers(_ views: [NSView], fromDeltaX deltaX: CGFloat, entering: Bool) {
        guard abs(deltaX) > 0.5 else { return }
        let duration = entering ? enterDuration : slideExitDuration
        for view in views where !view.isHidden {
            view.wantsLayer = true
            guard let layer = view.layer else { continue }
            let slide = CABasicAnimation(keyPath: "transform.translation.x")
            slide.fromValue = deltaX
            slide.toValue = CGFloat(0)
            slide.duration = duration
            slide.timingFunction = easeOut
            layer.add(slide, forKey: slideKey)
        }
    }

    /// Immediately cancels all pin enter/exit/slide animations and restores resting layer state.
    static func reset(pins: [NSView], followers: [NSView], restOpacity: Float = 1) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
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
        CATransaction.commit()
    }
}
