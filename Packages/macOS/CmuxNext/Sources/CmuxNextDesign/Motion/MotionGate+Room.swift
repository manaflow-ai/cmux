public import QuartzCore

extension MotionGate {
    /// Hides a layer at once while a `token` move from rest has more than `part` of its way left, and shows it from then
    /// to that move's end: the step is as long as the move's own animation (``springAnimation(_:_:from:to:)``) and starts
    /// with it when both are added in one transaction. A layer that a move starts narrower than nothing (a split's new
    /// pane's clip and outline, its rect less its padding, while the pane is narrower than its padding) has a size below
    /// zero until then, and a frame with a size below zero is no frame. The step adds -1 to the layer's opacity, so it
    /// hides the layer whatever opacity it has or fades to meanwhile, and adds nothing once it shows.
    public func hiddenUntil(_ token: MotionSpring, left part: Double) -> CAKeyframeAnimation {
        let spring = self.spring(token)
        let time = spring.settlingTime(within: 0.002)
        let shows = part > 0.002 && part < 1 ? min(spring.settlingTime(within: part), time) : part >= 1 ? 0 : time
        return hidden(until: shows, of: time)
    }

    /// The same step for a time the caller found: hidden for `shows` seconds of `duration`, then shown to its end (the
    /// sum of the moves of two acts on two springs has no closed form for its zero).
    public func hidden(until shows: Double, of duration: Double) -> CAKeyframeAnimation {
        let step = CAKeyframeAnimation(keyPath: "opacity")
        step.calculationMode = .discrete
        step.isAdditive = true
        step.values = [NSNumber(value: Float(-1)), NSNumber(value: Float(0))]
        step.keyTimes = [0, NSNumber(value: duration > 0 ? shows / duration : 1), 1]
        step.duration = duration
        return step
    }

    /// Holds a layer at `from` opacity until `duration` elapses, then steps discretely to `to` (held forward on the
    /// render server so completion visibility never waits on a stalled main thread). Non-positive or non-finite
    /// durations hold `to` immediately with a minimal positive duration (`1e-6`) because Core Animation treats
    /// `duration == 0` as `0.25 s`.
    public func stepOpacity(from: Float, to: Float, after duration: TimeInterval) -> CAKeyframeAnimation {
        let step = CAKeyframeAnimation(keyPath: "opacity")
        step.calculationMode = .discrete
        let active = duration.isFinite && duration > 0
        step.values = [NSNumber(value: active ? from : to), NSNumber(value: to)]
        step.keyTimes = [0, 1, 1]
        step.duration = active ? max(duration, 1e-6) : 1e-6
        step.fillMode = .forwards
        step.isRemovedOnCompletion = false
        return step
    }
}
