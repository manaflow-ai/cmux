import Foundation
import Testing

#if os(iOS)
import CmuxConnectivityTelemetry
import CmuxTelemetryUplink
@testable import CmuxMobileSettings

/// Who setup asks the Share diagnostics question: only a person who has the switch and never used it.
@MainActor @Suite struct DiagnosticsOptInOfferTests {
    @Test func anAppStoreUserWithNoStoredChoiceIsAsked() {
        #expect(DiagnosticsOptInOffer.isDue(bundleID: "com.cmux.app", audience: .everyone, storedChoice: nil))
    }

    /// A saved answer is kept on a relaunch and after an update, whichever it was.
    @Test func aStoredChoiceIsNeverAskedAgain() {
        #expect(!DiagnosticsOptInOffer.isDue(bundleID: "com.cmux.app", audience: .everyone, storedChoice: true))
        #expect(!DiagnosticsOptInOffer.isDue(bundleID: "com.cmux.app", audience: .everyone, storedChoice: false))
    }

    @Test func staffAreNeverAsked() {
        for stored in [nil, true, false] as [Bool?] {
            #expect(!DiagnosticsOptInOffer.isDue(bundleID: "com.cmux.app", audience: .team, storedChoice: stored))
        }
        #expect(!DiagnosticsOptInOffer.isDue(bundleID: "com.cmux.app", audience: ConnectivityAudience(email: "someone@manaflow.ai"), storedChoice: nil))
        #expect(!DiagnosticsOptInOffer.isDue(bundleID: "com.cmux.app", audience: ConnectivityAudience(email: "someone@cmux.com"), storedChoice: nil))
        #expect(DiagnosticsOptInOffer.isDue(bundleID: "com.cmux.app", audience: ConnectivityAudience(email: "someone@example.com"), storedChoice: nil))
    }

    @Test func cmuxInternalIsNeverAsked() {
        for audience in ConnectivityAudience.allCases {
            for stored in [nil, true, false] as [Bool?] {
                #expect(!DiagnosticsOptInOffer.isDue(bundleID: "dev.cmux.app.internal", audience: audience, storedChoice: stored))
            }
        }
    }

    /// A build that sends nothing has no switch and no question.
    @Test func developmentBuildsAreNeverAsked() {
        for bundle in ["dev.cmux.mobile", "dev.cmux.mobile.some-tag", "dev.cmux.app.beta", nil] as [String?] {
            for audience in ConnectivityAudience.allCases {
                #expect(!DiagnosticsOptInOffer.isDue(bundleID: bundle, audience: audience, storedChoice: nil))
            }
        }
    }

    /// The question appears exactly where Settings has the switch.
    @Test func theQuestionFollowsTheSettingsSwitch() {
        for bundle in ["com.cmux.app", "dev.cmux.app.internal", "dev.cmux.mobile", nil] as [String?] {
            for audience in ConnectivityAudience.allCases {
                #expect(DiagnosticsOptInOffer.isDue(bundleID: bundle, audience: audience, storedChoice: nil)
                    == (HelpPage.sharing(bundleID: bundle, audience: audience) == .choice))
            }
        }
    }

    /// The live check reads the stored choice: a test bundle is a development build, so it is never due here,
    /// and storing a choice never makes it due.
    @Test func theLiveCheckReadsTheStoredChoice() throws {
        let suite = "DiagnosticsOptInOfferTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let before = DiagnosticsOptInOffer.isDue(email: "someone@example.com", defaults: defaults)
        #expect(before == (HelpPage.currentSharing(audience: .everyone) == .choice))
        TelemetryPreference.setUserChoice(false, defaults: defaults)
        #expect(!DiagnosticsOptInOffer.isDue(email: "someone@example.com", defaults: defaults))
        TelemetryPreference.setUserChoice(true, defaults: defaults)
        #expect(!DiagnosticsOptInOffer.isDue(email: "someone@example.com", defaults: defaults))
    }

    #if DEBUG && targetEnvironment(simulator)
    @Test func theTestHookForgetsAChoiceOnlyWhenAsked() throws {
        let suite = "DiagnosticsOptInOfferTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        TelemetryPreference.setUserChoice(true, defaults: defaults)
        DiagnosticsOptInOffer.forgetChoiceForTests(environment: [:], defaults: defaults)
        #expect(TelemetryPreference.userChoice(defaults) == true)
        DiagnosticsOptInOffer.forgetChoiceForTests(environment: ["CMUX_MOBILE_TEST_DIAGNOSTICS_FORGET": "1"], defaults: defaults)
        #expect(TelemetryPreference.userChoice(defaults) == nil)
    }
    #endif
}
#endif
