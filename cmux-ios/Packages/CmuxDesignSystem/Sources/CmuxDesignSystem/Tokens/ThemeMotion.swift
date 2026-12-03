import SwiftUI

/// A spring named by what it is for.
public struct ThemeSpring: Sendable, Hashable {
    public let duration: Double
    public let bounce: Double

    public init(duration: Double, bounce: Double) {
        self.duration = duration
        self.bounce = bounce
    }

    public var animation: Animation { .spring(duration: duration, bounce: bounce) }
}

/// Motion tokens. Under Reduce Motion every spring becomes the `snap` crossfade
/// (``SwiftUICore/View/themeAnimation(_:value:)``).
public struct ThemeMotion: Sendable, Hashable {
    public var snap = ThemeSpring(duration: 0.25, bounce: 0)
    public var smooth = ThemeSpring(duration: 0.35, bounce: 0)
    public var snappy = ThemeSpring(duration: 0.35, bounce: 0.12)
    public var drawer = ThemeSpring(duration: 0.42, bounce: 0)
    public var gentle = ThemeSpring(duration: 0.5, bounce: 0)
    public var springBack = ThemeSpring(duration: 0.3, bounce: 0.3)
    public var shimmerPeriod: Double = 1.6
    /// How long a load runs before its skeleton shows, so a fast load never flashes.
    public var skeletonDelay: Duration = .milliseconds(250)
    public var toastDuration: Duration = .seconds(3)
    public var staggerStep: Double = 0.05

    public init() {}
}

extension View {
    /// Animates with `spring`, or with a `snap` crossfade when Reduce Motion is on.
    public func themeAnimation<V: Equatable>(_ spring: KeyPath<ThemeMotion, ThemeSpring>, value: V) -> some View {
        modifier(ThemeAnimation(spring: spring, value: value))
    }
}

private struct ThemeAnimation<V: Equatable>: ViewModifier {
    let spring: KeyPath<ThemeMotion, ThemeSpring>
    let value: V
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? theme.motion.snap.animation : theme.motion[keyPath: spring].animation, value: value)
    }
}
