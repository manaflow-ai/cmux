import CmuxDesignSystem
import Observation
import SwiftUI
import UIKit

/// The app's appearance override.
enum AppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case light, dark, system

    var id: String { rawValue }

    var title: String {
        switch self {
        case .light: "Light"
        case .dark: "Dark"
        case .system: "System"
        }
    }

    var interfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .light: .light
        case .dark: .dark
        case .system: .unspecified
        }
    }
}

/// This iPhone's own settings, kept in `UserDefaults` under the keys the rest of the app reads.
///
/// Only a setting whose behavior exists in this app is here. Each write goes to `UserDefaults` at
/// once, so the reader (the design system's `Haptics`, the appearance modifier) sees it on its
/// next read.
@MainActor
@Observable
final class SettingsPreferences {
    enum Key {
        /// Light, Dark or System (`AppearanceMode`'s raw value). Absent means System.
        static let appearance = "cmuxMobile.settings.appearance"
        /// Haptic feedback, the key `CmuxDesignSystem.Haptics` reads. Absent means on.
        static let hapticsEnabled = Haptics.settingKey
    }

    var appearance: AppearanceMode {
        didSet { defaults.set(appearance.rawValue, forKey: Key.appearance) }
    }

    var hapticsEnabled: Bool {
        didSet { defaults.set(hapticsEnabled, forKey: Key.hapticsEnabled) }
    }

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        appearance = defaults.string(forKey: Key.appearance).flatMap(AppearanceMode.init(rawValue:)) ?? .system
        hapticsEnabled = defaults.object(forKey: Key.hapticsEnabled) as? Bool ?? true
    }
}

/// Applies the Light, Dark or System choice to every window of the app, and again whenever the
/// choice changes.
private struct AppearancePreferenceModifier: ViewModifier {
    @AppStorage(SettingsPreferences.Key.appearance) private var stored = AppearanceMode.system.rawValue

    func body(content: Content) -> some View {
        content.onChange(of: stored, initial: true) { _, raw in
            let style = (AppearanceMode(rawValue: raw) ?? .system).interfaceStyle
            for scene in UIApplication.shared.connectedScenes {
                guard let windowScene = scene as? UIWindowScene else { continue }
                for window in windowScene.windows where window.overrideUserInterfaceStyle != style {
                    window.overrideUserInterfaceStyle = style
                }
            }
        }
    }
}

extension View {
    /// Keeps the app in the appearance chosen in Settings (Light, Dark or System).
    ///
    /// The app's root applies it, so the choice holds from launch. Settings applies it too, so a
    /// tap on a tile shows at once.
    public func settingsAppearance() -> some View {
        modifier(AppearancePreferenceModifier())
    }
}
