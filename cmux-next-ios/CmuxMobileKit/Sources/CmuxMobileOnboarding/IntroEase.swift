import CoreGraphics
import Foundation

/// Easing helpers for onboarding's motion: the welcome intro, setup's pages and
/// Connect your Mac's art. Every value is a pure function of the time since its
/// motion started, so each motion is one clock and never drifts.
enum IntroEase {
    static func clamp(_ x: Double) -> Double { min(max(x, 0), 1) }
    /// Linear progress of `t` through the window `a...b`, clamped to 0...1.
    static func seg(_ t: Double, _ a: Double, _ b: Double) -> Double { clamp((t - a) / (b - a)) }
    static func inOut(_ x: Double) -> Double { x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2 }
    static func out(_ x: Double) -> Double { 1 - pow(1 - x, 3) }
    static func outQuint(_ x: Double) -> Double { 1 - pow(1 - x, 5) }
    static func inCubic(_ x: Double) -> Double { x * x * x }
    static func outBack(_ x: Double, overshoot s: Double = 1.6) -> Double {
        let c3 = s + 1
        return 1 + c3 * pow(x - 1, 3) + s * pow(x - 1, 2)
    }
    /// A critically under-damped spring from 0 to 1, as SwiftUI's
    /// `.spring(duration:bounce:)` moves, `x` seconds in.
    static func spring(_ x: Double, duration: Double, bounce: Double) -> Double {
        guard x > 0 else { return 0 }
        guard x < duration else { return 1 }
        let zeta = 1 - bounce
        let omega = 2 * Double.pi / duration
        let damped = omega * (1 - zeta * zeta).squareRoot()
        return 1 - exp(-zeta * omega * x) * (cos(damped * x) + zeta * omega / damped * sin(damped * x))
    }
    static func lerp(_ a: CGFloat, _ b: CGFloat, _ x: Double) -> CGFloat { a + (b - a) * CGFloat(x) }
    static func lerp(_ a: CGPoint, _ b: CGPoint, _ x: Double) -> CGPoint {
        CGPoint(x: lerp(a.x, b.x, x), y: lerp(a.y, b.y, x))
    }
}
