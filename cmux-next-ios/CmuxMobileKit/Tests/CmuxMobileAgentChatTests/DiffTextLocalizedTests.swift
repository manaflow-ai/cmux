#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileDiff

/// The diff viewer had no catalog: "3 files changed", "Mark Viewed", "Wrap Lines", "Next file", the
/// line menu and every VoiceOver label read English on every phone (2026-12-17, German phone). Its
/// words come from the module's own catalog now; English is unchanged, and counts use plural forms.
@MainActor @Suite struct DiffTextLocalizedTests {
    @Test func englishIsUnchanged() {
        #expect(DiffText.filesChanged(1) == "1 file changed")
        #expect(DiffText.filesChanged(3) == "3 files changed")
        #expect(DiffText.viewedOf(2, 5) == "2 of 5 viewed")
        #expect(DiffText.expandLines(1) == "Expand 1 line")
        #expect(DiffText.expandLines(20) == "Expand 20 lines")
        #expect(DiffText.subtitleFiles("Turn 3", 1) == "Turn 3 · 1 file")
        #expect(DiffText.counts(additions: 12, deletions: 1) == "12 additions, 1 deletion")
        #expect(DiffText.addedLine(" 4", "let x = 1") == "added line 4: let x = 1")
        #expect([DiffText.markViewed, DiffText.wrapLines, DiffText.nextFile] == ["Mark Viewed", "Wrap Lines", "Next file"])
        #expect(DiffViewerState.Layout.split.title == "Split")
    }

    @Test func germanPicksItsPluralForms() throws {
        let path = try #require(DiffText.catalogBundle.path(forResource: "de", ofType: "lproj"))
        let german = try #require(Bundle(path: path))
        let changed = german.localizedString(forKey: "mobile.diff.filesChanged", value: "-", table: nil)
        #expect(String.localizedStringWithFormat(changed, 1) == "1 Datei geändert")
        #expect(String.localizedStringWithFormat(changed, 3) == "3 Dateien geändert")
        #expect(german.localizedString(forKey: "mobile.diff.markViewed", value: "-", table: nil) == "Als angesehen markieren")
    }

    @Test func everyKeyIsInEveryLanguage() throws {
        let english = try #require(DiffText.catalogBundle.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
        let keys = ["mobile.diff.filesChanged", "mobile.diff.viewedOf", "mobile.diff.markViewed", "mobile.diff.wrapLines",
                    "mobile.diff.hideWhitespace", "mobile.diff.showViewedFiles", "mobile.diff.nextFile", "mobile.diff.copyLine",
                    "mobile.diff.searchField", "mobile.diff.noMatches", "mobile.diff.expandLines", "mobile.diff.status.added"]
        for language in ["de", "fr", "es", "ar", "ja", "ko", "zh-Hans", "zh-Hant"] {
            let path = try #require(DiffText.catalogBundle.path(forResource: language, ofType: "lproj"), "no \(language).lproj")
            let table = try #require(Bundle(path: path))
            for key in keys {
                let word = table.localizedString(forKey: key, value: "-", table: nil)
                let base = english.localizedString(forKey: key, value: "-", table: nil)
                #expect(word != "-" && word != key, "\(language) has no \(key)")
                // A plural entry's raw value is its format ("%#@value@") in every language: compare the text it formats.
                #expect(String.localizedStringWithFormat(word, 3) != String.localizedStringWithFormat(base, 3),
                        "\(language) \(key) is still English")
            }
        }
    }
}
#endif
