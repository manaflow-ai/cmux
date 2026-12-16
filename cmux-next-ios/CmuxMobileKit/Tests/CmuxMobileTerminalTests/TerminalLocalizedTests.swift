#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileTerminal

/// The key bar, the composer, the find bar, the Files and Links sheet and the terminal's notices come
/// from this module's catalog: on a German phone the key bar's VoiceOver names ("More keys", "Hide
/// Keyboard", "Cursor joystick") and the composer's "Send" were English, because CmuxMobileTerminal had
/// no catalog and its lookups resolved in the app bundle.
@Suite struct TerminalLocalizedTests {
    private func german(_ key: String) -> String? { lookup(key, "de") }

    private func lookup(_ key: String, _ language: String) -> String? {
        guard let path = TerminalText.bundle.path(forResource: language, ofType: "lproj"), let bundle = Bundle(path: path) else { return nil }
        let value = bundle.localizedString(forKey: key, value: "\u{0}", table: nil)
        return value == "\u{0}" ? nil : value
    }

    @Test func keyBarIsGerman() {
        #expect(german("More keys") == "Weitere Tasten")
        #expect(german("Hide Keyboard") == "Tastatur ausblenden")
        #expect(german("Cursor joystick") == "Cursor-Joystick")
        #expect(german("Customize Keys") == "Tasten anpassen")
        #expect(german("mobile.terminal.key.controlLetter") == "Control %@")
    }

    @Test func composerAndSheetsAreGerman() {
        #expect(german("Send") == "Senden")
        #expect(german("Add Attachment") == "Anhang hinzufügen")
        #expect(german("Files and Links") == "Dateien und Links")
        #expect(german("%lld of %lld") == "%1$lld von %2$lld")
        #expect(german("Connecting to %@…") == "Verbinden mit %@…")
    }

    @Test func englishReadsAsBefore() {
        #expect(lookup("Hide Keyboard", "en") == "Hide Keyboard")
        #expect(lookup("%lld of %lld", "en") == "%1$lld of %2$lld")
    }
}
#endif
