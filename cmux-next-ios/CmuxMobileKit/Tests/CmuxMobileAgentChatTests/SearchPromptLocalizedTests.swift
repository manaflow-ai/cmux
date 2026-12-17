#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileAgentChat
@testable import CmuxMobileDesign
@testable import CmuxMobileModel

/// The Workspaces search field said "Search" and the tab bar's Search and Feed tabs kept their English
/// titles on a German phone (2026-12-17): `prompt: "Search"` is a LocalizedStringKey looked up in the
/// app's bundle, which has no catalog, and the tab titles were plain Strings. Each comes from its
/// module's catalog now; English is unchanged.
@MainActor @Suite struct SearchPromptLocalizedTests {
    static let cases: [(Bundle, String, String)] = [
        (PullDownSearchText.catalogBundle, "mobile.design.search.prompt", "Suchen"),
        (WorkspaceBulkClose.catalogBundle, "mobile.navigation.search", "Suchen"),
        (WorkspaceBulkClose.catalogBundle, "mobile.navigation.feed", "Feed"),
        (ChatSpokenCounts.catalogBundle, "mobile.agentChat.events.filter", "Filtern"),
    ]

    @Test func englishIsUnchanged() {
        #expect(PullDownSearchText.prompt == "Search")
        #expect(MobileNavigationText.search == "Search")
        #expect(MobileNavigationText.feed == "Feed")
    }

    @Test func everyLanguageHasTheWords() throws {
        for (bundle, key, german) in Self.cases {
            for language in ["de", "fr", "es", "ar", "ja", "ko", "zh-Hans", "zh-Hant"] {
                let path = try #require(bundle.path(forResource: language, ofType: "lproj"), "no \(language).lproj")
                let table = try #require(Bundle(path: path))
                let word = table.localizedString(forKey: key, value: "-", table: nil)
                #expect(word != "-" && word != key, "\(language) has no \(key)")
                if language == "de" { #expect(word == german, "\(key) in German") }
            }
        }
    }
}
#endif
