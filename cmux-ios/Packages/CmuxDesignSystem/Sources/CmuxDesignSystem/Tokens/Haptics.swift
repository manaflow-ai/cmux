import SwiftUI
import UIKit

/// The app's haptics, named by the moment they mark. All of them stay silent while the person's
/// "Haptic feedback" setting is off or Low Power Mode is on.
public struct Haptics: Sendable {
    /// The `UserDefaults` key the Settings toggle writes.
    public static let settingKey = "cmux.settings.hapticsEnabled"

    private let defaults: @Sendable () -> UserDefaults

    public init(defaults: @escaping @Sendable () -> UserDefaults = { .standard }) {
        self.defaults = defaults
    }

    public var isEnabled: Bool {
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return false }
        return defaults().object(forKey: Self.settingKey) as? Bool ?? true
    }

    /// Send, submit, approve.
    @MainActor public func impact() { impact(intensity: 1) }
    /// A drag crossing its threshold.
    @MainActor public func threshold() { impact(intensity: 0.5) }
    /// A copy confirmation.
    @MainActor public func copy() { impact(intensity: 0.7) }
    /// A tab, team, segment or picker change.
    @MainActor public func selection() {
        guard isEnabled else { return }
        UISelectionFeedbackGenerator().selectionChanged()
    }
    @MainActor public func success() { notify(.success) }
    @MainActor public func warning() { notify(.warning) }
    @MainActor public func error() { notify(.error) }

    @MainActor private func impact(intensity: CGFloat) {
        guard isEnabled else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: intensity)
    }

    @MainActor private func notify(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        guard isEnabled else { return }
        UINotificationFeedbackGenerator().notificationOccurred(type)
    }
}
