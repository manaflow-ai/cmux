import CmuxTelemetryUplink
import Foundation
import Testing
@testable import CmuxMobileModel

/// Who setup asks about Share diagnostics: every build and every account, cmux team and cmux INTERNAL included, while
/// no choice is stored (a fresh install). A saved choice, from this install, an earlier version or another account
/// on this phone, is never asked about again, and it decides on every build.
@Suite struct DiagnosticsSharingModeTests {
    private func defaults() -> UserDefaults {
        let suite = "DiagnosticsSharingModeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test func theDefaultMatchesSettings() {
        #expect(DiagnosticsSharingMode.rule(bundleID: "com.cmux.app", isTeam: false) == .offByDefault)
        #expect(DiagnosticsSharingMode.rule(bundleID: "com.cmux.app", isTeam: true) == .onByDefault)
        #expect(DiagnosticsSharingMode.rule(bundleID: "dev.cmux.app.internal", isTeam: false) == .onByDefault)
        #expect(DiagnosticsSharingMode.rule(bundleID: "dev.cmux.app.internal", isTeam: true) == .onByDefault)
        #expect(DiagnosticsSharingMode.rule(bundleID: "dev.cmux.mobile.tag", isTeam: false) == .offByDefault)
        #expect(DiagnosticsSharingMode.rule(bundleID: "dev.cmux.mobile.tag", isTeam: true) == .offByDefault)
        #expect(DiagnosticsSharingMode.rule(bundleID: "com.cmux.app.beta", isTeam: false) == .offByDefault)
        #expect(DiagnosticsSharingMode.rule(bundleID: nil, isTeam: false) == .offByDefault)
    }

    @Test func everyoneIsAskedWhileNoChoiceIsStored() {
        #expect(DiagnosticsSharingMode.offersOnboardingChoice(storedChoice: nil))
    }

    @Test func aStoredChoiceIsNeverAskedAgain() {
        #expect(!DiagnosticsSharingMode.offersOnboardingChoice(storedChoice: true))
        #expect(!DiagnosticsSharingMode.offersOnboardingChoice(storedChoice: false))
    }

    /// The stored choice wins over every build's default, both ways.
    @Test func aStoredChoiceDecidesOnEveryBuild() {
        for bundle in ["com.cmux.app", "dev.cmux.app.internal", "dev.cmux.mobile.tag"] {
            for isTeam in [false, true] {
                #expect(DiagnosticsSharingMode.shares(isTeam: isTeam, storedChoice: true, bundleID: bundle))
                #expect(!DiagnosticsSharingMode.shares(isTeam: isTeam, storedChoice: false, bundleID: bundle))
            }
        }
        #expect(DiagnosticsSharingMode.shares(isTeam: true, storedChoice: nil, bundleID: "com.cmux.app"))
        #expect(DiagnosticsSharingMode.shares(isTeam: false, storedChoice: nil, bundleID: "dev.cmux.app.internal"))
        #expect(!DiagnosticsSharingMode.shares(isTeam: false, storedChoice: nil, bundleID: "com.cmux.app"))
        #expect(!DiagnosticsSharingMode.shares(isTeam: true, storedChoice: nil, bundleID: "dev.cmux.mobile.tag"))
    }

    /// Against the stored preference itself: offered until the person answers either way, and the answer is what the
    /// uplink and Sentry read (default off on the App Store until then).
    @Test func theStoredPreferenceDecides() {
        let defaults = defaults()
        let offered = { DiagnosticsSharingMode.offersOnboardingChoice(storedChoice: TelemetryPreference.userChoice(defaults)) }
        #expect(offered())
        #expect(TelemetryPreference.appStoreShares(defaults) == false)
        TelemetryPreference.setUserChoice(false, defaults: defaults)
        #expect(!offered())
        #expect(TelemetryPreference.appStoreShares(defaults) == false)
        TelemetryPreference.setUserChoice(true, defaults: defaults)
        #expect(!offered())
        #expect(TelemetryPreference.appStoreShares(defaults) == true)
        #if DEBUG
        DiagnosticsSharingMode.forgetChoiceForTesting(defaults: defaults)
        #expect(offered())
        #endif
    }

    /// A simulator asks only with the UI test switch, so the other UI suites' setup walks stay as they are; a phone
    /// asks without it.
    @Test func simulatorsAskOnlyWithTheTestSwitch() {
        let defaults = defaults()
        #if targetEnvironment(simulator)
        #expect(!DiagnosticsSharingMode.offersOnboardingChoice(defaults: defaults, environment: [:]))
        #else
        #expect(DiagnosticsSharingMode.offersOnboardingChoice(defaults: defaults, environment: [:]))
        #endif
        #expect(DiagnosticsSharingMode.offersOnboardingChoice(defaults: defaults, environment: ["CMUX_MOBILE_TEST_DIAGNOSTICS_CHOICE": "1"]))
        TelemetryPreference.setUserChoice(false, defaults: defaults)
        #expect(!DiagnosticsSharingMode.offersOnboardingChoice(defaults: defaults, environment: ["CMUX_MOBILE_TEST_DIAGNOSTICS_CHOICE": "1"]))
    }
}
