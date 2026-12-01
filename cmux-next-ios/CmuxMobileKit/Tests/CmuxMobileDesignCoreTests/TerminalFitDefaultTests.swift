import CmuxMobileDesignCore
import Foundation
import Testing

/// Leo, 2026-11-30 23:40Z: "the phone got the resized like 59 or whatever 72 38 39 32 etc thing from
/// the mac and then the mac itself was feeding that representation to the phone", and 23:42Z: "we can
/// just put beack all the beahviour that wee switched" (ask-9fbf2faf9a, ask-c53af4b8cb).
///
/// #69185 made the phone-claimed grid the default, but a phone that stored Off (Settings showed Off
/// until #70514; "Keep the Mac's Size" per program) stayed on the projection.
struct TerminalFitDefaultTests {
    private static func fresh() -> UserDefaults {
        let name = "TerminalFitDefaultTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func theLiteralMirrorIsTheDefault() {
        #expect(TerminalFitDefault.fitToPhone)
    }

    @Test func storedOffsFromTheProjectionEraAreForgottenOnce() {
        let defaults = Self.fresh()
        defaults.set(false, forKey: TerminalFitDefault.globalKey)
        defaults.set(false, forKey: TerminalFitDefault.programKeyPrefix + "zsh")
        defaults.set(false, forKey: TerminalFitDefault.programKeyPrefix + "claude")
        TerminalFitDefault.restoreLiteralMirrorOnce(defaults)
        #expect(defaults.object(forKey: TerminalFitDefault.globalKey) == nil)
        #expect(defaults.object(forKey: TerminalFitDefault.programKeyPrefix + "zsh") == nil)
        #expect(defaults.object(forKey: TerminalFitDefault.programKeyPrefix + "claude") == nil)
        #expect(defaults.bool(forKey: TerminalFitDefault.restoredKey))
    }

    @Test func storedOnsAndOtherKeysStay() {
        let defaults = Self.fresh()
        defaults.set(true, forKey: TerminalFitDefault.programKeyPrefix + "vim")
        defaults.set(false, forKey: "cmuxMobile.settings.terminalPlainScroll")
        TerminalFitDefault.restoreLiteralMirrorOnce(defaults)
        #expect(defaults.object(forKey: TerminalFitDefault.programKeyPrefix + "vim") as? Bool == true)
        #expect(defaults.object(forKey: "cmuxMobile.settings.terminalPlainScroll") as? Bool == false)
    }

    @Test func aChoiceMadeAfterTheRestoreStays() {
        let defaults = Self.fresh()
        TerminalFitDefault.restoreLiteralMirrorOnce(defaults)
        defaults.set(false, forKey: TerminalFitDefault.globalKey)
        defaults.set(false, forKey: TerminalFitDefault.programKeyPrefix + "htop")
        TerminalFitDefault.restoreLiteralMirrorOnce(defaults)
        #expect(defaults.object(forKey: TerminalFitDefault.globalKey) as? Bool == false)
        #expect(defaults.object(forKey: TerminalFitDefault.programKeyPrefix + "htop") as? Bool == false)
    }
}
