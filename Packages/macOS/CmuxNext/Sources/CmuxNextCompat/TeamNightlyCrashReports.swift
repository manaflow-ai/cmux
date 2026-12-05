public import Foundation

/// The one rule for a cmux team member's NIGHTLY: with no choice made, it sends crash reports
/// (`CrashReportingPolicy.crashReportsOptIn`), and Settings shows Send Crash Reports and Analytics
/// as on (`SettingsBuildDefaults.thisBuild`). Both read this, so the row says what the app does.
/// Everyone else, and every other channel, stays off until the person turns it on.
public nonisolated enum TeamNightlyCrashReports {
    /// The app preference that holds the person's choice (`AnonymousTelemetryConsent.preferenceKey`).
    public static let choiceKey = "sendAnonymousTelemetry"
    /// The app preference that says this Mac's signed-in account was, at its last change, a member
    /// of the cmux team (`CrashReportIdentity.TeamMemberRecord` writes it).
    public static let memberKey = "cmux.next.crashReporting.cmuxTeamMember"

    /// Whether `bundleID` is a NIGHTLY bundle (`com.cmuxterm.app.nightly`, or a tag under it) of a
    /// Release compile.
    /// - Parameters:
    ///   - bundleID: The bundle identifier.
    ///   - isDebugBuild: Whether this is a Debug compile (always DEV).
    public static func isNightly(bundleID: String?, isDebugBuild: Bool) -> Bool {
        guard !isDebugBuild, let id = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        let nightly = "com.cmuxterm.app.nightly"
        return id == nightly || id.hasPrefix(nightly + ".")
    }

    /// Whether this launch sends crash reports with no choice made: a NIGHTLY on a Mac whose
    /// account is recorded as a cmux team member, and the person never chose.
    /// - Parameters:
    ///   - defaults: The app's own defaults.
    ///   - bundleID: The bundle identifier.
    ///   - isDebugBuild: Whether this is a Debug compile.
    public static func applies(in defaults: UserDefaults, bundleID: String?, isDebugBuild: Bool) -> Bool {
        defaults.object(forKey: choiceKey) == nil && isNightly(bundleID: bundleID, isDebugBuild: isDebugBuild)
            && defaults.bool(forKey: memberKey)
    }
}
