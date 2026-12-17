#if canImport(Darwin)
import Foundation
import Testing
@testable import CmuxMobileMarkdown

/// A code card's "Show all N lines", its copy button's VoiceOver label and the Select text sheet's title read
/// English on every phone: CmuxMobileMarkdown had no string catalog. They come from its own catalog now.
@MainActor @Suite struct MarkdownTextLocalizedTests {
    @Test func everyWordIsTranslated() throws {
        let keys = ["selectText", "copied", "copyCode", "showAllLines", "showSomeOf", "showMoreOf", "showLast"].map { "mobile.markdown.\($0)" }
        for language in ["de", "fr", "es", "ar", "ja", "ko", "zh-Hans", "zh-Hant"] {
            let path = try #require(MarkdownText.catalogBundle.path(forResource: language, ofType: "lproj"), "no \(language).lproj")
            let table = try #require(Bundle(path: path))
            for key in keys {
                let word = table.localizedString(forKey: key, value: "-", table: nil)
                #expect(word != "-" && word != key, "\(language) has no \(key)")
            }
        }
        let path = try #require(MarkdownText.catalogBundle.path(forResource: "de", ofType: "lproj"))
        let german = try #require(Bundle(path: path))
        #expect(german.localizedString(forKey: "mobile.markdown.selectText", value: "-", table: nil) == "Text auswählen")
        let lines = german.localizedString(forKey: "mobile.markdown.showAllLines", value: "-", table: nil)
        #expect(String.localizedStringWithFormat(lines, 40) == "Alle 40 Zeilen anzeigen")
    }
}
#endif
