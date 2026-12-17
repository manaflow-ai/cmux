#if canImport(Darwin)
import Foundation
import Testing
@testable import CmuxMobileModel

/// English plurals built by hand (`n == 1 ? "1 terminal" : "\(n) terminals"`) read English on every phone and had
/// two forms where Arabic needs six: a saved tab group's summary, the workspace grid's "3 tabs", the Feed's
/// "1 earlier update" (2026-12-17). They are plural entries in the catalogs; the Linux guard flags the hand form.
@Suite struct HandPluralsLocalizedTests {
    private func table(_ language: String) throws -> Bundle {
        try #require(WorkspaceBulkClose.catalogBundle.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)), "no \(language).lproj")
    }

    @Test func englishIsUnchanged() {
        #expect(SavedTabGroup(id: "g", terminals: 1, browsers: 0, isOpen: false).summary == "1 terminal")
        #expect(SavedTabGroup(id: "g", terminals: 2, browsers: 1, isOpen: false).summary == "2 terminals, 1 browser tab")
        #expect(SavedTabGroup(id: "g", terminals: 0, browsers: 0, isOpen: false).summary == "No tabs")
    }

    @Test func germanAndArabicPickTheirForms() throws {
        let de = try table("de"), ar = try table("ar")
        let terminals = de.localizedString(forKey: "mobile.tabGroup.terminals", value: "-", table: nil)
        #expect(String.localizedStringWithFormat(terminals, 1) == "1 Terminal")
        #expect(String.localizedStringWithFormat(terminals, 2) == "2 Terminals")
        #expect(de.localizedString(forKey: "mobile.tabGroup.noTabs", value: "-", table: nil) == "Keine Tabs")
        // Arabic's dual: "two terminals" is its own word, never "2" plus the plural. The plural form is picked by the
        // locale the format is given (`localizedStringWithFormat` uses the test process's English, whose 2 is "other").
        let arabic = ar.localizedString(forKey: "mobile.tabGroup.terminals", value: "-", table: nil)
        #expect(String(format: arabic, locale: Locale(identifier: "ar"), 2) == "طرفيتان")
    }
}
#endif
