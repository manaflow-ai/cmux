public import QuartzCore
public import Foundation
public import CmuxNextDesignTokens

/// Presentation-layer sampling and proportional fade retargeting for interruptible animations.
@MainActor
public struct MotionPresentation {
    public init() {}
    /// Returns the live starting value of an active, non-repeating, non-additive `CABasicAnimation`
    /// on `keyPath` when `layer.presentation()` is still `nil` (before the first render-server commit
    /// or on a headless layer), avoiding a jump to the model `toValue`.
    static func uncommittedValue(_ layer: CALayer, _ keyPath: String) -> Any? {
        guard let anim = layer.animation(forKey: keyPath) as? CABasicAnimation,
              !anim.isAdditive, !anim.autoreverses, anim.repeatCount == 0 else { return nil }
        if anim.beginTime > 0 {
            let now = layer.convertTime(CACurrentMediaTime(), from: nil)
            if now <= anim.beginTime { return anim.fromValue }
            if anim.duration > 0, now >= anim.beginTime + anim.duration {
                return (anim.fillMode == .forwards || anim.fillMode == .both) ? anim.toValue : nil
            }
            if anim.duration > 0, let from = anim.fromValue as? NSNumber, let to = anim.toValue as? NSNumber {
                let progress = min(max((now - anim.beginTime) / anim.duration, 0), 1)
                let value = from.doubleValue + (to.doubleValue - from.doubleValue) * progress
                if from.objCType.pointee == CChar(UInt8(ascii: "f")) { return Float(value) }
                return NSNumber(value: value)
            }
        }
        return anim.fromValue
    }

    /// Sets a scalar `Float` property via `gate` with `token`'s duration scaled proportionally to
    /// `abs(value - start) / fullSpan` so interrupting a partial fade settles briskly. Full-span fades
    /// keep the exact token duration; zero-span reversals attach a minimal positive duration (`1e-4` s,
    /// avoiding Core Animation's 0.25 s default for `0`) and report `duration: 0`.
    @discardableResult
    public static func setProportional(_ gate: MotionGate, _ layer: CALayer, _ keyPath: String, to value: Float,
                                       fade token: MotionFade, fullSpan: Float,
                                       from: Float? = nil) -> (animation: CAAnimation?, duration: TimeInterval) {
        let start = from ?? (Motion.presentationValue(layer, keyPath) as? NSNumber)?.floatValue ?? value
        let full = gate.duration(token)
        guard full > 0 else {
            CATransaction.begin()
            defer { CATransaction.commit() }
            Motion.setModel(layer, keyPath, value)
            layer.removeAnimation(forKey: keyPath)
            return (nil, 0)
        }
        let ratio = fullSpan > 0 ? min(max(Double(abs(value - start) / fullSpan), 0), 1) : 1
        let scaled = ratio >= 1 - 1e-5 ? full : max(full * ratio, 1e-4)
        let animation = gate.set(layer, keyPath, to: value, duration: scaled, from: start)
        return (animation, ratio <= 1e-5 ? 0 : scaled)
    }
}
