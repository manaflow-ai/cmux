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

    /// A Fit to Phone "off" saved while projection was the default kept a terminal projected after
    /// #69185 flipped the default. Leo, 2026-11-30: "we can just put beack all the beahviour that wee
    /// switched". The first launch drops them (global and per program) once; later choices stay.
    @Test func aProjectionEraOffIsForgottenOnceAndALaterOffStays() throws {
        let suite = "cmuxMobile.tests.fit-to-phone-era.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let global = TerminalFitDefault.globalKey
        let claude = TerminalFitDefault.programKeyPrefix + "claude"
        let vim = TerminalFitDefault.programKeyPrefix + "vim"
        defaults.set(false, forKey: global)
        defaults.set(false, forKey: claude)
        defaults.set(true, forKey: vim)

        #expect(SettingsStore(defaults: defaults).terminalFitToPhone)
        #expect(defaults.object(forKey: global) == nil)
        #expect(defaults.object(forKey: claude) == nil)
        #expect(defaults.object(forKey: vim) as? Bool == true)

        defaults.set(false, forKey: global)
        defaults.set(false, forKey: claude)
        #expect(!SettingsStore(defaults: defaults).terminalFitToPhone)
        #expect(defaults.object(forKey: claude) as? Bool == false)
        #expect(!TerminalFitDefault.forgetProjectionEraChoices(defaults))
    }
}
