import SwiftUI
import UIKit

/// A spring by duration and bounce, usable from SwiftUI and UIKit alike.
public struct Spring: Sendable, Hashable {
    public let duration: Double
    public let bounce: Double

    public init(duration: Double, bounce: Double) {
        self.duration = duration
        self.bounce = bounce
    }

    public var animation: Animation { .spring(duration: duration, bounce: bounce) }

    /// UIKit timing. `initialVelocity` is in units of the remaining distance per second.
    public func timingParameters(initialVelocity: CGFloat = 0) -> UISpringTimingParameters {
        UISpringTimingParameters(dampingRatio: CGFloat(1 - bounce), initialVelocity: CGVector(dx: initialVelocity, dy: 0))
    }

    @MainActor
    public func animator(initialVelocity: CGFloat = 0) -> UIViewPropertyAnimator {
        UIViewPropertyAnimator(duration: duration, timingParameters: timingParameters(initialVelocity: initialVelocity))
    }
}

/// Motion tokens. A view animates with one of these, never with a literal duration.
///
/// Under Reduce Motion, movement and scale become a `snap`-length crossfade and the shimmer stops:
/// use ``Motion/resolved(_:reduceMotion:)`` or the `.motion(_:value:)` modifier, which read the
/// environment for you.
public enum Motion {
    /// Small state flips: icon swaps, chip selection, a pill fading in.
    public static let snap = Spring(duration: 0.25, bounce: 0)
    /// Expand and collapse.
    public static let smooth = Spring(duration: 0.35, bounce: 0)
    /// Things that arrive: a new row, a card, a toast.
    public static let snappy = Spring(duration: 0.35, bounce: 0.12)
    /// A drawer following a pan.
    public static let drawer = Spring(duration: 0.42, bounce: 0)
    /// Screen-level crossfades.
    public static let gentle = Spring(duration: 0.5, bounce: 0)
    /// Rubber bands returning to rest.
    public static let springBack = Spring(duration: 0.3, bounce: 0.3)

    /// One sweep of a skeleton's shimmer, in seconds.
    public static let shimmerPeriod: Double = 1.6
    /// One turn of a spinner, in seconds.
    public static let spinnerPeriod: Double = 0.9
    /// How long a list waits before it shows skeleton rows, so a fast load never flashes them.
    public static let skeletonDelay: Duration = .milliseconds(250)
    /// The x offsets of an "invalid" shake, over `shakeDuration`.
    public static let shakeOffsets: [CGFloat] = [0, -8, 8, -6, 6, -3, 0]
    public static let shakeDuration: Double = 0.4

    /// The animation to use for `spring`: itself, or a `snap` crossfade under Reduce Motion.
    public static func resolved(_ spring: Spring, reduceMotion: Bool) -> Animation {
        reduceMotion ? snap.animation : spring.animation
    }

    public static let all: [(name: String, spring: Spring, use: String)] = [
        ("snap", snap, "Icon swaps, chip selection"),
        ("smooth", smooth, "Expand and collapse"),
        ("snappy", snappy, "Things that arrive"),
        ("drawer", drawer, "A drawer following a pan"),
        ("gentle", gentle, "Screen-level crossfades"),
        ("springBack", springBack, "Rubber bands"),
    ]
}

extension View {
    /// Animates changes of `value` with a motion token, honoring Reduce Motion.
    public func motion<Value: Equatable>(_ spring: Spring, value: Value) -> some View {
        modifier(MotionModifier(spring: spring, value: value))
    }
}

private struct MotionModifier<Value: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let spring: Spring
    let value: Value

    func body(content: Content) -> some View {
        content.animation(Motion.resolved(spring, reduceMotion: reduceMotion), value: value)
    }
}
