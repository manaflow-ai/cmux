public import AppKit
public import Foundation
public import CmuxNextDesignTokens

extension MotionGate {
    /// How long an agent cursor glide whose cmux-cua plan takes `natural`
    /// seconds plays: ``MotionTunables/agentCursorGlideScale`` of it, at most
    /// ``MotionTunables/agentCursorGlideMax``, scaled by `ui.animationSpeed`.
    /// Nil when movement does not animate (this gate's category or the master
    /// switch off, Reduce Motion, speed off, a live resize of `window`): the cursor then moves at once.
    ///
    /// - Parameters:
    ///   - natural: The plan's own duration, in seconds.
    ///   - window: The window that shows the cursor.
    /// - Returns: The duration to play, or nil to move at once.
    public func agentCursorGlideDuration(_ natural: TimeInterval, in window: NSWindow?) -> TimeInterval? {
        guard animatesMovement(in: window), natural > 0 else { return nil }
        let short = min(natural * MotionTunables.agentCursorGlideScale.value, MotionTunables.agentCursorGlideMax.value)
        return policy.scaled(short)
    }
}

extension MotionGate {
    /// Moves `layer.position` to `to`, gliding from `from` over
    /// ``agentCursorGlideDuration(_:in:)`` of `natural` on the fade curve.
    /// With no glide (Reduce Motion, speed off, this gate or the master switch
    /// off, a live resize) the layer moves at once. Returns the glide's
    /// length in seconds, 0 when it moved at once.
    @discardableResult
    public func glideAgentCursor(_ layer: CALayer, from: CGPoint, to: CGPoint, natural: TimeInterval) -> TimeInterval {
        CATransaction.begin()
        defer { CATransaction.commit() }
        Motion.setModel(layer, "position", NSValue(point: to))
        guard from != to, let played = agentCursorGlideDuration(natural, in: Motion.window(showing: layer)), played > 0 else {
            layer.removeAnimation(forKey: "position")
            return 0
        }
        let glide = CABasicAnimation(keyPath: "position")
        glide.fromValue = NSValue(point: from)
        glide.toValue = NSValue(point: to)
        glide.duration = played
        glide.timingFunction = Motion.fadeCurve
        Motion.add(glide, to: layer, keyPath: "position", trace: "agentCursor.glide")
        return played
    }

    /// An agent cursor's click ripple on `ripple`, starting `delay` seconds
    /// from now (after a glide): it grows from `from` to `to` times its size
    /// while it fades from `opacity` to 0, ``MotionFade/clickPulse`` long.
    /// Reduce Motion keeps only the fade, at the ring's full size; speed
    /// "off" shows no ripple. The ring's model opacity stays as it is (0 at
    /// rest), so the ripple ends hidden.
    @discardableResult
    public func clickRipple(_ ripple: CALayer, from: CGFloat = 0.4, to: CGFloat = 1.6, opacity: Float = 0.9,
                            after delay: TimeInterval = 0) -> CAAnimation? {
        ripple.removeAnimation(forKey: Self.clickRippleKey)
        let duration = self.duration(.clickPulse)
        guard duration > 0 else { return nil }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = opacity
        fade.toValue = 0
        let grows = animatesMovement(in: Motion.window(showing: ripple))
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = grows ? from : to
        scale.toValue = to
        let group = CAAnimationGroup()
        group.animations = [fade, scale]
        group.duration = duration
        group.timingFunction = Motion.fadeCurve
        if delay > 0 { group.beginTime = ripple.convertTime(CACurrentMediaTime(), from: nil) + delay }
        group.fillMode = .backwards
        Motion.add(group, to: ripple, keyPath: Self.clickRippleKey, trace: "agentCursor.clickRipple")
        return group
    }

    /// The key of ``clickRipple(_:from:to:opacity:after:)``'s animation, for removing it.
    public static let clickRippleKey = "agentCursor.clickRipple"
}
