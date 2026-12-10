import CmuxNextDesignTokens
public import QuartzCore

extension MotionGate {
    /// A stepped opacity pulse (`appearance.statusIndicator.pulse` `stepped`), or nil when loops are off:
    /// ``MotionSteppedPulse/reference``'s frames over its 2 s period, each held until the next.
    public func steppedPulseAnimation() -> CAAnimation? {
        guard period(.pulse) != nil else { return nil }
        let frames = MotionSteppedPulse.reference
        let pulse = CAKeyframeAnimation(keyPath: "opacity")
        pulse.values = frames.values.map { NSNumber(value: $0) }
        pulse.keyTimes = frames.keyTimes.map { NSNumber(value: $0) }
        pulse.calculationMode = .discrete
        pulse.duration = MotionSteppedPulse.period
        pulse.repeatCount = .infinity
        pulse.isRemovedOnCompletion = false
        return pulse
    }
}
