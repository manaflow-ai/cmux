#if canImport(Darwin)
import Foundation
import Testing
@testable import CmuxMobileBrowserStream

/// The streamed browser's words ("Reopening the page…", "Your Mac stopped this page.", "Open in Safari", the key
/// bar's VoiceOver names) read English on every phone: the module looked them up with no catalog of its own.
/// They come from the module's catalog now; English is unchanged.
@MainActor @Suite struct BrowserTextLocalizedTests {
    static var catalog: Bundle { StreamedBrowserModel.catalogBundle }

    @Test func englishIsUnchanged() {
        #expect(StreamedBrowserModel.reconnectingText == "Reconnecting browser…")
        #expect(StreamedBrowserModel.refusalText(code: "file_missing") == "There's no such file on this Mac.")
        #expect(StreamedBrowserPage.unavailableText == "Browser tabs aren't available from this Mac.")
    }

    @Test func everyWordIsTranslated() throws {
        let english = try #require(Self.catalog.path(forResource: "en", ofType: "lproj")).appending("/Localizable.strings")
        let keys = try #require(NSDictionary(contentsOfFile: english) as? [String: String]).keys
        #expect(keys.count >= 40)
        for language in ["de", "fr", "es", "ar", "ja", "ko", "zh-Hans", "zh-Hant"] {
            let path = try #require(Self.catalog.path(forResource: language, ofType: "lproj"), "no \(language).lproj")
            let table = try #require(Bundle(path: path))
            for key in keys {
                let word = table.localizedString(forKey: key, value: "-", table: nil)
                #expect(word != "-" && word != key, "\(language) has no \(key)")
            }
        }
        let path = try #require(Self.catalog.path(forResource: "de", ofType: "lproj"))
        let german = try #require(Bundle(path: path))
        #expect(german.localizedString(forKey: "mobile.browser.macStopped", value: "-", table: nil) == "Dein Mac hat diese Seite beendet.")
    }
}
#endif
