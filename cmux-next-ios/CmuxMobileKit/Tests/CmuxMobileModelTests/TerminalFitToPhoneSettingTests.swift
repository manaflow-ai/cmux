import CmuxMobileDesignCore
import Foundation
import Testing
@testable import CmuxMobileModel

/// The Settings toggle reads the terminal's Fit to Phone default (`TerminalFitDefault`): a fresh install
/// shows it on, as every page then claims the phone's grid (#69185), and a stored choice stays.
/// Leo, 2026-11-30: "this is still the fucked up version of the terminal though".
@MainActor struct TerminalFitToPhoneSettingTests {
    @Test func aFreshInstallShowsFitToPhoneOnAndAStoredOffStays() throws {
        let suite = "cmuxMobile.tests.fit-to-phone.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(SettingsStore(defaults: defaults).terminalFitToPhone == TerminalFitDefault.fitToPhone)
        #expect(SettingsStore(defaults: defaults).terminalFitToPhone)

        defaults.set(false, forKey: "cmuxMobile.settings.terminalFitToPhone")
        #expect(!SettingsStore(defaults: defaults).terminalFitToPhone)
    }
}
