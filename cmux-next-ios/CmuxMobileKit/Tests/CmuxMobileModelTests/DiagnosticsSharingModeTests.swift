import CmuxTelemetryUplink
import Foundation
import Testing
@testable import CmuxMobileModel

/// Who setup asks about Share diagnostics: only an App Store account that is not the cmux team's, and only while
/// no choice is stored (a fresh install). A saved choice, from this install, an earlier version or another account
/// on this phone, is never asked about again; the team and cmux INTERNAL are never asked.
@Suite struct DiagnosticsSharingModeTests {
    private func defaults() -> UserDefaults {
        let suite = "DiagnosticsSharingModeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test func theRuleMatchesSettings() {
        #expect(DiagnosticsSharingMode.rule(bundleID: "com.cmux.app", isTeam: false) == .choice)
        #expect(DiagnosticsSharingMode.rule(bundleID: "com.cmux.app", isTeam: true) == .always)
        #expect(DiagnosticsSharingMode.rule(bundleID: "dev.cmux.app.internal", isTeam: false) == .always)
        #expect(DiagnosticsSharingMode.rule(bundleID: "dev.cmux.app.internal", isTeam: true) == .always)
        #expect(DiagnosticsSharingMode.rule(bundleID: "dev.cmux.mobile.tag", isTeam: false) == .none)
        #expect(DiagnosticsSharingMode.rule(bundleID: "com.cmux.app.beta", isTeam: false) == .none)
        #expect(DiagnosticsSharingMode.rule(bundleID: nil, isTeam: false) == .none)
    }

    @Test func anOrdinaryAppStoreAccountWithNoChoiceIsOffered() {
        #expect(DiagnosticsSharingMode.offersOnboardingChoice(mode: .choice, isTeam: false, storedChoice: nil))
    }

    @Test func aSavedChoiceIsNeverAskedAgain() {
        #expect(!DiagnosticsSharingMode.offersOnboardingChoice(mode: .choice, isTeam: false, storedChoice: true))
        #expect(!DiagnosticsSharingMode.offersOnboardingChoice(mode: .choice, isTeam: false, storedChoice: false))
    }

    @Test func staffAndInternalAreNeverAsked() {
        // A team account on the App Store build, cmux INTERNAL, and a team account even where the build gives a choice.
        #expect(!DiagnosticsSharingMode.offersOnboardingChoice(mode: .always, isTeam: true, storedChoice: nil))
        #expect(!DiagnosticsSharingMode.offersOnboardingChoice(mode: .always, isTeam: false, storedChoice: nil))
        #expect(!DiagnosticsSharingMode.offersOnboardingChoice(mode: .choice, isTeam: true, storedChoice: nil))
    }

    @Test func buildsThatSendNothingAreNeverAsked() {
        #expect(!DiagnosticsSharingMode.offersOnboardingChoice(mode: .none, isTeam: false, storedChoice: nil))
    }

    /// The App Store build with a non-team account, against the stored preference itself: offered until the person
    /// answers either way, and the answer is what the uplink and Sentry read (default off until then).
    @Test func theStoredPreferenceDecides() {
        let defaults = defaults()
        let offered = {
            DiagnosticsSharingMode.offersOnboardingChoice(
                mode: DiagnosticsSharingMode.rule(bundleID: "com.cmux.app", isTeam: false),
                isTeam: false, storedChoice: TelemetryPreference.userChoice(defaults))
        }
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

    @Test func currentIgnoresTheTestSwitchOutsideASimulatorDebugBuildOrWithoutIt() {
        #expect(DiagnosticsSharingMode.current(isTeam: false, bundleID: "com.cmux.app", environment: [:]) == .choice)
        #expect(DiagnosticsSharingMode.current(isTeam: true, bundleID: "com.cmux.app", environment: [:]) == .always)
        #expect(DiagnosticsSharingMode.current(isTeam: false, bundleID: "dev.cmux.mobile", environment: [:]) == .none)
    }
}
