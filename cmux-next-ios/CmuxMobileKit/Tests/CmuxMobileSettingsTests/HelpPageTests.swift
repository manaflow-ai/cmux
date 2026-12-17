import Foundation
import Testing

#if os(iOS)
import CmuxConnectivityTelemetry
import CmuxTelemetryUplink
@testable import CmuxMobileSettings

/// Settings → Share diagnostics (the root's switch): who may switch sharing off (docs/OBSERVABILITY.md, "Who sends").
@MainActor @Suite struct HelpPageTests {
    @Test func appStoreBuildLetsAnonymousAccountsChoose() {
        #expect(HelpPage.sharing(bundleID: "com.cmux.app", audience: .everyone) == .choice)
    }

    /// cmux β is the AppStore configuration: it showed no row, so its testers outside the team could not opt in.
    @Test func publicBetaHasTheAppStoreChoice() {
        #expect(HelpPage.sharing(bundleID: "com.cmux.app.beta", audience: .everyone) == .choice)
        #expect(HelpPage.sharing(bundleID: "com.cmux.app.beta", audience: .team) == .always)
    }

    @Test func teamAccountsAndTestFlightAlwaysShare() {
        #expect(HelpPage.sharing(bundleID: "com.cmux.app", audience: .team) == .always)
        #expect(HelpPage.sharing(bundleID: "dev.cmux.app.internal", audience: .everyone) == .always)
        #expect(HelpPage.sharing(bundleID: "dev.cmux.app.internal", audience: .team) == .always)
    }

    @Test func developmentBuildsShowNoSharingRow() {
        #expect(HelpPage.sharing(bundleID: "dev.cmux.mobile", audience: .everyone) == .none)
        #expect(HelpPage.sharing(bundleID: "dev.cmux.mobile.dev", audience: .team) == .none)
        #expect(HelpPage.sharing(bundleID: nil, audience: .everyone) == .none)
    }

    @Test func switchStartsAtTheAppStoreDefaultAndStoresTheChoice() throws {
        let suite = "HelpPageTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // An upgrade without a saved choice behaves like a new install.
        #expect(!TelemetryPreference.appStoreShares(defaults))
        #expect(TelemetryPreference.appStoreShares(defaults) == TelemetryPreference.appStoreDefaultOn)
        TelemetryPreference.setUserChoice(true, defaults: defaults)
        #expect(TelemetryPreference.appStoreShares(defaults))
        TelemetryPreference.setUserChoice(false, defaults: defaults)
        #expect(!TelemetryPreference.appStoreShares(defaults))
        TelemetryPreference.setUserChoice(nil, defaults: defaults)
        #expect(TelemetryPreference.appStoreShares(defaults) == TelemetryPreference.appStoreDefaultOn)
    }
}
#endif
