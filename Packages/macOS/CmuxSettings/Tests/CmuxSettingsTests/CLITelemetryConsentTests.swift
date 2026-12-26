import CmuxSettings
import Foundation
import Testing

/// The `cmux` CLI sends error reports only when the app it belongs to would:
/// the person's "Send anonymous telemetry" choice in that app's preferences,
/// the `DisableTelemetry` managed policy, and `DO_NOT_TRACK`.
struct CLITelemetryConsentTests {
    private static let forcedMirrorPrefix = "forced."

    private static let probe: ManagedDevicePolicy.ForcedObjectProbe = { defaults, key in
        defaults.object(forKey: forcedMirrorPrefix + key)
    }

    private func makeSuite(_ label: String) throws -> (UserDefaults, () -> Void) {
        let suiteName = "CLITelemetryConsentTests.\(label).\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suiteName))
        return (defaults, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func consent(
        _ defaults: UserDefaults,
        environment: [String: String] = [:]
    ) -> CLITelemetryConsent {
        CLITelemetryConsent(
            appDefaults: defaults,
            policy: ManagedDevicePolicy(
                defaults: defaults,
                releaseDomainDefaults: nil,
                forcedObject: Self.probe
            ),
            environment: environment
        )
    }

    @Test func unsetChoiceFollowsTheAppDefault() throws {
        let (defaults, cleanup) = try makeSuite("unset")
        defer { cleanup() }

        #expect(consent(defaults).allowsReports == AppCatalogSection().sendAnonymousTelemetry.defaultValue)
    }

    @Test func turningTelemetryOffInTheAppStopsCLIReports() throws {
        let (defaults, cleanup) = try makeSuite("optedOut")
        defer { cleanup() }

        AppCatalogSection().sendAnonymousTelemetry.set(false, in: defaults)

        #expect(!consent(defaults).allowsReports)
    }

    @Test func managedDisableTelemetryWinsOverTheChoice() throws {
        let (defaults, cleanup) = try makeSuite("managed")
        defer { cleanup() }

        AppCatalogSection().sendAnonymousTelemetry.set(true, in: defaults)
        defaults.set(
            true,
            forKey: Self.forcedMirrorPrefix + ManagedDevicePolicyKey.disableTelemetry.rawValue
        )

        #expect(!consent(defaults).allowsReports)
    }

    @Test func doNotTrackStopsCLIReports() throws {
        let (defaults, cleanup) = try makeSuite("dnt")
        defer { cleanup() }

        AppCatalogSection().sendAnonymousTelemetry.set(true, in: defaults)

        #expect(!consent(defaults, environment: ["DO_NOT_TRACK": "1"]).allowsReports)
        #expect(!consent(defaults, environment: ["DO_NOT_TRACK": "true"]).allowsReports)
        #expect(consent(defaults, environment: ["DO_NOT_TRACK": "0"]).allowsReports)
        #expect(consent(defaults, environment: ["DO_NOT_TRACK": "false"]).allowsReports)
        #expect(consent(defaults, environment: ["DO_NOT_TRACK": " "]).allowsReports)
    }

    @Test func optedInWithNoSignalAllowsReports() throws {
        let (defaults, cleanup) = try makeSuite("optedIn")
        defer { cleanup() }

        AppCatalogSection().sendAnonymousTelemetry.set(true, in: defaults)

        #expect(consent(defaults).allowsReports)
    }

    @Test func unknownAppSendsNothing() {
        #expect(!CLITelemetryConsent(appBundleIdentifier: nil, environment: [:]).allowsReports)
    }
}
