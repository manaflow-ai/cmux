public import QuartzCore
public import CmuxNextDesignTokens

extension MotionGate {
    /// An extension's window nudge (`effect.shake`): `amplitude` points left and right, damped back
    /// to rest within `MotionScale.large`, the scale's ceiling. Additive on `transform.translation.x`,
    /// so it rides on whatever transform the layer has and ends where it began; nil when this gate's
    /// loops are off (Reduce Motion, calm mode, the animation settings off): nothing moves then.
    public func shakeAnimation(amplitude: CGFloat) -> CAAnimation? {
        guard animatesLoops, amplitude > 0 else { return nil }
        let shake = CAKeyframeAnimation(keyPath: "transform.translation.x")
        shake.values = [0, -amplitude, amplitude, -amplitude * 0.6, amplitude * 0.6, -amplitude * 0.25, 0]
        shake.duration = MotionScale.large
        shake.isAdditive = true
        let (c1x, c1y, c2x, c2y) = MotionScale.easeOut
        shake.timingFunction = CAMediaTimingFunction(controlPoints: c1x, c1y, c2x, c2y)
        return shake
    }
}
