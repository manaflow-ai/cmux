import SwiftUI
import UIKit

/// Whether the phone is in Low Power Mode: what the app turns off then (haptics) reads it here.
///
/// A DEBUG launch argument, `-cmux-mobile-low-power`, holds it on in the simulator, which has no
/// Low Power Mode switch, so a UI test can run the Low Power path.
public enum LowPowerMode {
    public static var isOn: Bool {
        #if DEBUG
        if forced { return true }
        #endif
        return ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    #if DEBUG
    private static let forced = ProcessInfo.processInfo.arguments.contains("-cmux-mobile-low-power")
    #endif
}

/// Haptics, by what happened rather than by generator.
///
/// All of them are off when the person turned Haptic Feedback off in Settings, and in Low Power
/// Mode. The system's own haptics switch applies on top, as for every app.
@MainActor
public enum Haptics {
    /// The `UserDefaults` key the Settings toggle writes. Absent means on. It is the key the
    /// app has always used, so the person's choice carries over.
    public nonisolated static let settingKey = "cmuxMobile.settings.hapticsEnabled"

    public nonisolated static var isEnabled: Bool {
        if LowPowerMode.isOn { return false }
        return UserDefaults.standard.object(forKey: settingKey) as? Bool ?? true
    }

    /// Send, submit, approve.
    public static func send() { impact(.light, intensity: 1) }
    /// A copy that worked.
    public static func copy() { impact(.light, intensity: 0.7) }
    /// A pan crossing the point where letting go commits it.
    public static func threshold() { impact(.light, intensity: 0.5) }
    /// A team, segment or picker change.
    public static func selection() {
        guard isEnabled else { return }
        UISelectionFeedbackGenerator().selectionChanged()
    }
    /// Signed in, paired.
    public static func success() { notify(.success) }
    /// A request for the person arrived on the screen they are looking at.
    public static func warning() { notify(.warning) }
    /// A send, a sign-in or a code failed.
    public static func error() { notify(.error) }

    private static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle, intensity: CGFloat) {
        guard isEnabled else { return }
        UIImpactFeedbackGenerator(style: style).impactOccurred(intensity: intensity)
    }

    private static func notify(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        guard isEnabled else { return }
        UINotificationFeedbackGenerator().notificationOccurred(type)
    }
}

extension View {
    /// Plays `feedback` when `trigger` changes, only while haptics are enabled.
    public func haptic<Trigger: Equatable>(_ feedback: SensoryFeedback, trigger: Trigger) -> some View {
        sensoryFeedback(trigger: trigger) { _, _ in
            Haptics.isEnabled ? feedback : nil
        }
    }
}
