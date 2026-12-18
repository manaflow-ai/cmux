import CmuxNextBrowser
import Foundation
import Testing

struct OmnibarCmuxLinkPrivacyTests {
    @Test(arguments: [
        "cmux-nightly://tab/tab_0123456789abcdef0123456789abcdef",
        "cmux://session/abc",
        "CMUX-DEV-preview:/workspace/ws_oops",
        "cmux-nightly:",
        "cmux:artifact/art_example",
        "paste cmux-nightly:/pane/pane_private here",
    ])
    func internalTextStaysLocal(_ text: String) throws {
        #expect(!OmniboxRemoteSuggestions.allows(text, resolver: OmniboxResolver()))
        let request = try preloadWithWebRow(text)
        #expect(request == nil)
    }

    @Test func ordinarySearchStillWorks() throws {
        let text = "cmux keyboard shortcuts"
        #expect(OmniboxRemoteSuggestions.allows(text, resolver: OmniboxResolver()))
        let request = try preloadWithWebRow(text)
        #expect(request?.text == text)
    }

    private func preloadWithWebRow(_ text: String) throws -> OmnibarPreloadRequest? {
        let url = try #require(URL(string: "https://example.com/"))
        var state = OmnibarState()
        state.phase = .editing
        state.edit.userText = text
        state.popup.rows = [BrowserSuggestion(kind: .history, title: "Example", detail: "", url: url, score: 1)]
        return OmnibarPreloadRequest.current(state)
    }
}
