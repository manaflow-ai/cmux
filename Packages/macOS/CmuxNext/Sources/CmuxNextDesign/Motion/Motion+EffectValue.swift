import Foundation
public import QuartzCore
public import CmuxNextDesignTokens

extension MotionGate {
    /// How long an extension's value beside the cursor (`effect.sparks` `text`, a combo count)
    /// stays fully visible before it fades: long enough to read a number while typing pauses.
    public static let effectValueHold: TimeInterval = 0.5

    /// An extension's value beside the cursor (`effect.sparks` `text`): held for
    /// ``effectValueHold``, then faded over `MotionScale.large`, while it rises `rise` points
    /// (negative in a flipped layer tree). Additive on `position.y` and over a model opacity of 0,
    /// so it ends invisible where it began. Its length follows `ui.animationSpeed`; nil when this
    /// gate's loops are off (Reduce Motion, calm mode, the animation settings off): nothing shows.
    @MainActor public func effectValueAnimation(rise: CGFloat) -> CAAnimation? {
        guard animatesLoops else { return nil }
        let total = (Self.effectValueHold + MotionScale.large) * speed.timeScale
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [1, 1, 0] as [Float]
        fade.keyTimes = [0, NSNumber(value: Self.effectValueHold / (Self.effectValueHold + MotionScale.large)), 1]
        let lift = CABasicAnimation(keyPath: "position.y")
        lift.fromValue = 0
        lift.toValue = rise
        lift.isAdditive = true
        let (c1x, c1y, c2x, c2y) = MotionScale.easeOut
        lift.timingFunction = CAMediaTimingFunction(controlPoints: c1x, c1y, c2x, c2y)
        let life = CAAnimationGroup()
        life.animations = [fade, lift]
        life.duration = total
        return life
    }
}
