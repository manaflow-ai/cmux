public import AppKit
public import Foundation
public import QuartzCore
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

    /// Glides an agent cursor `layer` from `start` to `point` over a length its source sets, as
    /// the Computer Use preview's cursor keeps the helper's own (`--glide-ms 150`): `seconds` at
    /// `ui.animationSpeed` (``MotionPolicy/scaled(_:)``) on the fade curve. At once when movement
    /// does not animate in the window that shows `layer` (this gate's category or the master
    /// switch off, Reduce Motion, speed off, a live resize).
    ///
    /// - Parameters:
    ///   - layer: The cursor's layer; its model position becomes `point` either way.
    ///   - point: Where the glide ends.
    ///   - start: Where it starts: the position on screen.
    ///   - seconds: The glide's length at the default speed.
    /// - Returns: The glide, added under the key `position`, or nil when the cursor moved at once.
    @discardableResult
    public func agentCursorGlide(_ layer: CALayer, to point: CGPoint, from start: CGPoint,
                                 over seconds: TimeInterval) -> CAAnimation? {
        let played = animatesMovement(in: Motion.window(showing: layer)) ? policy.scaled(seconds) : 0
        return set(layer, "position", to: NSValue(point: point), duration: played, from: NSValue(point: start))
    }
}
