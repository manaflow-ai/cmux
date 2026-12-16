#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileAuth

/// The Welcome screen's sign-in errors, team creation and account deletion messages come from
/// this module's catalog: on a German phone "Couldn't reach the sign-in service." was English,
/// because the model returned plain String literals.
@Suite struct AuthTextTests {
    private func german(_ key: String) -> String? { lookup(key, "de") }

    private func lookup(_ key: String, _ language: String) -> String? {
        guard let path = AuthText.bundle.path(forResource: language, ofType: "lproj"), let bundle = Bundle(path: path) else { return nil }
        let value = bundle.localizedString(forKey: key, value: "\u{0}", table: nil)
        return value == "\u{0}" ? nil : value
    }

    @Test func signInErrorsAreGerman() {
        #expect(german("mobile.auth.signIn.unreachable") == "Der Anmeldedienst ist nicht erreichbar. Prüfe deine Verbindung und versuche es erneut.")
        #expect(german("mobile.auth.signIn.failed") == "Anmeldung mit %@ fehlgeschlagen. Versuche es erneut.")
        #expect(german("mobile.auth.delete.failed") == "Dein Konto konnte nicht gelöscht werden. Versuche es erneut.")
    }

    @Test func englishReadsAsBefore() {
        #expect(lookup("mobile.auth.signIn.unreachable", "en") == "Couldn't reach the sign-in service. Check your connection and try again.")
        #expect(lookup("mobile.auth.teams.invalidName", "en") == "Team names are 1 to 120 characters.")
    }
}
#endif
