import Foundation
import Testing
@testable import CmuxMobileSettings

/// Settings titles resolve in this package's catalog. Before, a literal title looked in the app's main
/// bundle, which has no catalog, so a German phone read "General", "Devices", "Search Settings".
@Suite struct SettingsLocalizedTests {
    private func german(_ title: String.LocalizationValue) -> String {
        title.settingsText(locale: Locale(identifier: "de"))
    }

    @Test func rootTitlesReadInThePhonesLanguage() {
        #expect(german("General") == "Allgemein")
        #expect(german("Devices") == "Geräte")
        #expect(german("Appearance") == "Darstellung")
        #expect(german("Privacy & Security") == "Datenschutz & Sicherheit")
        #expect(german("Search Settings") == "Einstellungen durchsuchen")
    }

    @Test func aTitleWithoutAnEntryStaysItsEnglishKey() {
        #expect(german("No such Settings title") == "No such Settings title")
    }
}
