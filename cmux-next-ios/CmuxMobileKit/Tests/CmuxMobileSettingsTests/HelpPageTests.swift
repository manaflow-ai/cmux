import Foundation
import Testing

#if os(iOS)
import CmuxConnectivityTelemetry
import CmuxTelemetryUplink
@testable import CmuxMobileSettings

/// Settings → Help → Diagnostics: what each build shares before the person chooses (docs/OBSERVABILITY.md, "Who sends").
@MainActor @Suite struct HelpPageTests {
    @Test func appStoreAccountsStartOff() {
        #expect(HelpPage.sharing(bundleID: "com.cmux.app", audience: .everyone) == .offByDefault)
    }

    @Test func teamAccountsAndTestFlightStartOn() {
        #expect(HelpPage.sharing(bundleID: "com.cmux.app", audience: .team) == .onByDefault)
        #expect(HelpPage.sharing(bundleID: "dev.cmux.app.internal", audience: .everyone) == .onByDefault)
        #expect(HelpPage.sharing(bundleID: "dev.cmux.app.internal", audience: .team) == .onByDefault)
    }

    @Test func developmentBuildsStartOff() {
        #expect(HelpPage.sharing(bundleID: "dev.cmux.mobile", audience: .everyone) == .offByDefault)
        #expect(HelpPage.sharing(bundleID: "dev.cmux.mobile.dev", audience: .team) == .offByDefault)
        #expect(HelpPage.sharing(bundleID: nil, audience: .everyone) == .offByDefault)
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
