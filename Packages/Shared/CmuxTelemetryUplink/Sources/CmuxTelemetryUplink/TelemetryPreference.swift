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

    /// The stored choice, nil until the person makes one.
    public static func userChoice(_ defaults: UserDefaults = .standard) -> Bool? {
        defaults.object(forKey: key) as? Bool
    }

    /// Stores the choice; nil clears it.
    public static func setUserChoice(_ shared: Bool?, defaults: UserDefaults = .standard) {
        if let shared { defaults.set(shared, forKey: key) } else { defaults.removeObject(forKey: key) }
    }
}
