import AppKit
@testable import CmuxNextBrowser
@testable import CmuxNextBrowserCore
import Foundation
import Testing

/// A New Tab's omnibar is empty and shows its placeholder, as Chrome's: never the tab's internal
/// address (`chrome://newtab/`, `about:blank`, a remote desktop's `cmux://remote-view?…`), at
/// rest, focused or with full URLs on. Nightly 4620776893401 selected `chrome://newtab/` there
/// (https://github.com/manaflow-ai/cmux/issues/66268): its pinned app FFI release predated the
/// Rust New Tab rule, so the rule's call had no answer and read as "not the New Tab page".
@MainActor
struct OmnibarNewTabEmptyTests {
    nonisolated static let internalNewTabAddresses = [
        "chrome://newtab/", "chrome://newtab", "CHROME://NEWTAB/", "about:blank",
        "cmux://remote-view?host=vm-1&target=virtual&mode=control&via=cloud-rd",
    ]

    @Test(arguments: internalNewTabAddresses)
    func aNewTabsOmnibarIsEmpty(_ address: String) throws {
        let url = try #require(URL(string: address))
        #expect(BrowserURLDisplay.displayText(for: url) == "")
        #expect(BrowserURLDisplay.restingText(for: url) == "")
        #expect(BrowserURLDisplay.editingText(for: url) == "")
        for showsFullURLs in [false, true] {
            var state = OmnibarState(pageURL: url)
            state.showsFullURLs = showsFullURLs
            #expect(state.displayText == "", "\(address) full=\(showsFullURLs)")
            #expect(state.permanentText == "", "\(address) full=\(showsFullURLs)")
            for focus in [OmnibarInput.FocusSource.keyboard, .programmatic, .mouse] {
                let focused = OmnibarReducer.reduce(state, .focusGained(focus), resolver: OmniboxResolver()).state
                #expect(focused.fieldText == "", "\(address) focus=\(focus) full=\(showsFullURLs)")
            }
        }
    }

    /// Without the library's answer (a pinned app FFI release older than the op) the New Tab
    /// addresses still read as the New Tab page and a `chrome://` page still needs Chromium; a web
    /// page still does not.
    @Test func withoutTheLibrarysAnswerTheNewTabPageIsStillTheNewTabPage() throws {
        for text in ["chrome://newtab/", "chrome://newtab", "Chrome://NewTab/", "about:blank", "ABOUT:BLANK"] {
            #expect(BrowserNewTabPage.isNewTabPage(text, answer: nil), "\(text)")
        }
        #expect(!BrowserNewTabPage.isNewTabPage("https://example.com/", answer: nil))
        #expect(!BrowserNewTabPage.isNewTabPage("", answer: nil))
        #expect(!BrowserNewTabPage.isNewTabPage("about:blank", answer: false))
        #expect(BrowserNewTabPage.isNewTabPage("https://example.com/", answer: true))

        #expect(ChromiumInternalURL.needsChromium(try #require(URL(string: "chrome://newtab/")), answer: nil))
        #expect(ChromiumInternalURL.needsChromium(try #require(URL(string: "CHROME-EXTENSION://abc/p.html")), answer: nil))
        #expect(!ChromiumInternalURL.needsChromium(try #require(URL(string: "https://example.com/")), answer: nil))
        #expect(!ChromiumInternalURL.needsChromium(try #require(URL(string: "chrome://newtab/")), answer: false))
    }
}
