#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileShell

/// The Teams drawer, the plans page, the terminal tab menu and the shell's toasts come from this
/// module's catalog: on a German phone the Teams drawer's "Invite" button was English, because
/// CmuxMobileShell had no catalog and its lookups resolved in the app bundle.
@Suite struct ShellLocalizedTests {
    private func german(_ key: String) -> String? { lookup(key, "de") }

    private func lookup(_ key: String, _ language: String) -> String? {
        guard let path = ShellText.bundle.path(forResource: language, ofType: "lproj"), let bundle = Bundle(path: path) else { return nil }
        let value = bundle.localizedString(forKey: key, value: "\u{0}", table: nil)
        return value == "\u{0}" ? nil : value
    }

    @Test func teamsDrawerIsGerman() {
        #expect(german("Invite") == "Einladen")
        #expect(german("Create team") == "Team erstellen")
        #expect(german("Invite to %@") == "Zu %@ einladen")
    }

    @Test func shellScreensAreGerman() {
        #expect(german("Keep agents running with your Mac closed") == "Agents laufen weiter, auch wenn dein Mac zugeklappt ist")
        #expect(german("Connected Devices…") == "Verbundene Geräte…")
        #expect(german("Connecting to %@ through %@…") == "Verbindung zu %1$@ über %2$@…")
    }

    @Test func englishReadsAsBefore() {
        #expect(lookup("Invite", "en") == "Invite")
        #expect(lookup("Save %lld%%", "en") == "Save %lld%%")
    }
}
#endif
