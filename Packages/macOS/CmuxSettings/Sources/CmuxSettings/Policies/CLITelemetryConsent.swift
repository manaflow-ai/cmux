import Foundation

/// Whether the `cmux` command-line tool may send error reports.
///
/// The CLI runs outside the app, so it reads the app's own choices: the
/// person's "Send anonymous telemetry" setting in the app's preference
/// domain, and the `DisableTelemetry` managed policy. `DO_NOT_TRACK` set to
/// anything but `0` or `false` also keeps reports off. The privacy policy
/// promises that turning telemetry off stops crash and error reports from
/// every part of the app, the CLI included.
public struct CLITelemetryConsent: Sendable {
    /// Whether the CLI may send error reports.
    public let allowsReports: Bool

    /// Resolves consent from the app's preferences, managed policy and the
    /// process environment.
    ///
    /// - Parameters:
    ///   - appDefaults: The preference domain of the app the CLI belongs to.
    ///   - policy: The managed-device policy for that app.
    ///   - environment: The CLI process environment.
    public init(
        appDefaults: UserDefaults,
        policy: ManagedDevicePolicy,
        environment: [String: String]
    ) {
        if policy.isEnforced(.disableTelemetry) || Self.doNotTrack(in: environment) {
            allowsReports = false
            return
        }
        allowsReports = AppCatalogSection().sendAnonymousTelemetry.value(in: appDefaults)
    }

    /// Resolves consent for the app with `bundleIdentifier`, reading that
    /// app's preference domain. An unknown app sends nothing: its choice
    /// cannot be read, so it is treated as off.
    public init(appBundleIdentifier bundleIdentifier: String?, environment: [String: String]) {
        guard let appDefaults = bundleIdentifier.flatMap({ UserDefaults(suiteName: $0) }) else {
            self.init(allowsReports: false)
            return
        }
        self.init(
            appDefaults: appDefaults,
            policy: ManagedDevicePolicy(
                defaults: appDefaults,
                releaseDomainDefaults: ManagedDevicePolicy.defaultReleaseDomainDefaults(
                    bundleIdentifier: bundleIdentifier
                )
            ),
            environment: environment
        )
    }

    private init(allowsReports: Bool) {
        self.allowsReports = allowsReports
    }

    private static func doNotTrack(in environment: [String: String]) -> Bool {
        guard let raw = environment["DO_NOT_TRACK"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
            !raw.isEmpty
        else { return false }
        return raw != "0" && raw != "false"
    }
}
