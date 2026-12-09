import Foundation

/// The person's choice about sharing diagnostics (Settings → Help → Diagnostics → Share diagnostics).
///
/// Only an App Store build honours it: the cmux team and TestFlight builds always send
/// (docs/OBSERVABILITY.md, "Who sends"). Nil means the person has not chosen, and the build's
/// default applies (the uplink owns that default).
public struct TelemetryPreference {
    public init() {}
    /// The `UserDefaults` key the Settings switch and the uplink share.
    public static let key = "diagnostics.share"

    /// Whether an App Store build shares diagnostics until the person chooses. Off until the
    /// privacy-policy decision lands (PrivacyInfo.xcprivacy, the App Store Connect privacy label and
    /// the review note); flipping it is that PR's one-line change. The uplink, Sentry and the
    /// Settings switch all read this, never their own copy.
    public static let appStoreDefaultOn = false

    /// What an App Store build does now: the person's choice, else ``appStoreDefaultOn``.
    public static func appStoreShares(_ defaults: UserDefaults = .standard) -> Bool {
        userChoice(defaults) ?? appStoreDefaultOn
    }

    /// The stored choice, nil until the person makes one.
    public static func userChoice(_ defaults: UserDefaults = .standard) -> Bool? {
        defaults.object(forKey: key) as? Bool
    }

    /// Posted (on the default center) after ``setUserChoice(_:defaults:)``, so the uplink re-reads it
    /// at once instead of watching every `UserDefaults` change.
    public static let didChange = Notification.Name("dev.cmux.telemetry.preferenceDidChange")

    /// Stores the choice; nil clears it.
    public static func setUserChoice(_ shared: Bool?, defaults: UserDefaults = .standard) {
        if let shared { defaults.set(shared, forKey: key) } else { defaults.removeObject(forKey: key) }
        NotificationCenter.default.post(name: didChange, object: nil)
    }
}
