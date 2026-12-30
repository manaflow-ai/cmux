import CmuxNextBrowser
import CmuxNextBrowserCore
import Testing

@MainActor
struct MockBrowserTabFindTests {
    @Test func caseInsensitiveFindMatchesUnicodeCaseFoldedEquivalents() async {
        let tab = MockBrowserEngine().makeMockTab(BrowserTabConfiguration(initialURL: nil))
        tab.pageText = "ς Σ Straße aAaA"
        #expect(await tab.find("Σ", direction: .forward, caseSensitive: false) == BrowserFindResult(matchFound: true, matchCount: 2))
        #expect(await tab.find("STRASSE", direction: .forward, caseSensitive: false) == BrowserFindResult(matchFound: true, matchCount: 1))
        #expect(await tab.find("aa", direction: .forward, caseSensitive: false) == BrowserFindResult(matchFound: true, matchCount: 2))
        #expect(await tab.find("Σ", direction: .forward, caseSensitive: true) == BrowserFindResult(matchFound: true, matchCount: 1))
    }
}
