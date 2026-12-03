import CoreGraphics
import Foundation

/// Easing helpers for the welcome intro. Every value is a pure function of the time since the
/// intro started, so the intro is one clock and never drifts.
enum IntroEase {
    static func clamp(_ x: Double) -> Double { min(max(x, 0), 1) }
    /// Linear progress of `t` through the window `a...b`, clamped to 0...1.
    static func seg(_ t: Double, _ a: Double, _ b: Double) -> Double { clamp((t - a) / (b - a)) }
    static func inOut(_ x: Double) -> Double { x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2 }
    static func out(_ x: Double) -> Double { 1 - pow(1 - x, 3) }
    static func outQuint(_ x: Double) -> Double { 1 - pow(1 - x, 5) }
    static func inCubic(_ x: Double) -> Double { x * x * x }
    /// An under-damped spring from 0 to 1, as SwiftUI's `.spring(duration:bounce:)` moves,
    /// `x` seconds in.
    static func spring(_ x: Double, duration: Double, bounce: Double) -> Double {
        guard x > 0 else { return 0 }
        guard x < duration else { return 1 }
        let zeta = 1 - bounce
        let omega = 2 * Double.pi / duration
        let damped = omega * (1 - zeta * zeta).squareRoot()
        return 1 - exp(-zeta * omega * x) * (cos(damped * x) + zeta * omega / damped * sin(damped * x))
    }
}
