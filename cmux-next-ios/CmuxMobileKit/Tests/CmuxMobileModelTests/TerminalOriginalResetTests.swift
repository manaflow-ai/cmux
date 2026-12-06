import Foundation
import Testing
@testable import CmuxMobileModel

/// A phone that stored projection-era terminal choices gets the original terminal once
/// (Leo, 2026-11-30: "we can just put beack all the beahviour that wee switched").
@Suite struct TerminalOriginalResetTests {
    @Test func projectionEraChoicesAreRemovedOnce() throws {
        let suite = "TerminalOriginalResetTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "cmuxMobile.settings.terminalFitToPhone")
        defaults.set(true, forKey: "cmuxMobile.settings.terminalPlainScroll")
        defaults.set(true, forKey: "cmuxMobile.settings.terminalZoomFullScreenApps")
        defaults.set(["htop"], forKey: "cmuxMobile.terminalFitPrograms")
        defaults.set(false, forKey: "cmuxMobile.terminal.fitToPhone.claude")
        defaults.set(15, forKey: "cmuxMobile.settings.terminalFontSize")

        let removed = TerminalOriginalReset.runIfDue(defaults: defaults)

        #expect(removed == [
            "cmuxMobile.settings.terminalFitToPhone",
            "cmuxMobile.settings.terminalPlainScroll",
            "cmuxMobile.settings.terminalZoomFullScreenApps",
            "cmuxMobile.terminal.fitToPhone.claude",
            "cmuxMobile.terminalFitPrograms",
        ])
        #expect(defaults.object(forKey: "cmuxMobile.settings.terminalFitToPhone") == nil)
        #expect(defaults.object(forKey: "cmuxMobile.terminal.fitToPhone.claude") == nil)
        // Unrelated settings stay.
        #expect(defaults.integer(forKey: "cmuxMobile.settings.terminalFontSize") == 15)
    }

    @Test func aChoiceMadeAfterTheResetStays() throws {
        let suite = "TerminalOriginalResetTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        TerminalOriginalReset.runIfDue(defaults: defaults)
        defaults.set(false, forKey: "cmuxMobile.settings.terminalFitToPhone")

        #expect(TerminalOriginalReset.runIfDue(defaults: defaults).isEmpty)
        #expect(defaults.object(forKey: "cmuxMobile.settings.terminalFitToPhone") as? Bool == false)
    }
}
