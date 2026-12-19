import Foundation

/// The person's choices about sharing diagnostics: Settings → Share diagnostics (usage and
/// performance reports, the uplink) and Settings → Send crash reports (Sentry).
///
/// Only an App Store build honours it: the cmux team and cmux INTERNAL builds always send
/// (docs/OBSERVABILITY.md, "Who sends"). Nil means the person has not chosen, and the build's
/// default applies (the uplink owns that default).
public struct TelemetryPreference {
    public init() {}
    /// The `UserDefaults` key the Settings switch and the uplink share.
    public static let key = "diagnostics.share"

    /// The uplink and Settings share this fallback for new installs and upgrades (Sentry has its own,
    /// ``crashReportsDefaultOn``).
    /// An explicit choice always takes precedence for regular App Store accounts.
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
        // Before this switch only covered usage, an explicit choice here also decided crash reports
        // (``appStoreSendsCrashReports(_:)``). Pin crash reports to what they are now, so flipping usage
        // never flips them too.
        if crashReportsChoice(defaults) == nil {
            defaults.set(appStoreSendsCrashReports(defaults), forKey: crashReportsKey)
        }
        if let shared { defaults.set(shared, forKey: key) } else { defaults.removeObject(forKey: key) }
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    // MARK: Crash reports (Settings → Send crash reports)

    /// The `UserDefaults` key of the Send crash reports switch; only Sentry reads it.
    public static let crashReportsKey = "diagnostics.crashReports"

    /// Crash reports are on for a new App Store install until the person turns them off.
    public static let crashReportsDefaultOn = true

    /// Whether an App Store build sends crash reports now: the person's crash-report choice; else an
    /// explicit Share diagnostics choice made before the two were split (someone who turned sharing off
    /// keeps crash reports off); else ``crashReportsDefaultOn``.
    public static func appStoreSendsCrashReports(_ defaults: UserDefaults = .standard) -> Bool {
        crashReportsChoice(defaults) ?? userChoice(defaults) ?? crashReportsDefaultOn
    }

    /// The stored crash-report choice, nil until the person makes one.
    public static func crashReportsChoice(_ defaults: UserDefaults = .standard) -> Bool? {
        defaults.object(forKey: crashReportsKey) as? Bool
    }

    /// Stores the crash-report choice; nil clears it. Sentry hears it through
    /// `UserDefaults.didChangeNotification`.
    public static func setCrashReportsChoice(_ sends: Bool?, defaults: UserDefaults = .standard) {
        if let sends { defaults.set(sends, forKey: crashReportsKey) } else { defaults.removeObject(forKey: crashReportsKey) }
        NotificationCenter.default.post(name: didChange, object: nil)
    }
}
