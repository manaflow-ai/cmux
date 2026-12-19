import CmuxNextBrowser
import Foundation
import Testing

struct OmnibarCmuxLinkTests {
    private let page = URL(string: "https://example.org/original")
    private let link = "cmux-nightly://tab/tab_0123456789abcdef0123456789abcdef"

    @Test(arguments: [
        "cmux-nightly://tab/tab_0123456789abcdef0123456789abcdef",
        "cmux://pane/pane_example",
        "cmux-dev-preview://workspace/ws_example",
        "cmux://session/example?turn=2",
        "cmux://artifact/art_example",
        "https://cmux.com/deeplink/artifact?id=art_example",
        "https://cmux.com/ja/deeplink/artifact?id=art_example",
        "https://cmux.com/zh-CN/deeplink/artifact/?id=art_example"
    ])
    func returnAndPasteKeepTheOriginalPage(_ text: String) {
        let resolver = OmniboxResolver()
        #expect(BrowserURLResolver.cmuxLinkURL(" \(text) ")?.absoluteString == text)
        #expect(resolver.searchEngine.searchURL(for: text) == nil)
        var state = OmnibarState(pageURL: page)
        state.phase = .editing
        state.edit.userText = text
        for input in [OmnibarInput.key(.enter(.currentTab)), .key(.enterAddingTLD(.currentTab)), .pasteAndGo(text)] {
            let result = OmnibarReducer.reduce(state, input, resolver: resolver)
            #expect(result.state.pageURL == page)
            #expect(result.state.phase == .idle)
            #expect(result.effects.last == .ended(.cmuxLink(text, background: false)))
            #expect(!result.effects.contains { if case .typedNavigation = $0 { return true }; return false })
        }
    }

    @Test func rowClickAndComposition() throws {
        var state = OmnibarState(pageURL: page)
        state.phase = .editing
        state.edit.userText = link
        let url = try #require(URL(string: link))
        state.popup.rows = [BrowserSuggestion(kind: .navigate, title: "Preview", detail: "", url: url, score: 1)]
        let result = OmnibarReducer.reduce(state, .rowClick(row: 0, .newBackgroundTab), resolver: OmniboxResolver())
        #expect(result.effects.last == .ended(.cmuxLink(link, background: true)))
        #expect(result.state.pageURL == page)
        state.edit.marked = NSRange(location: 0, length: 1)
        let composing = OmnibarReducer.reduce(state, .key(.enter(.currentTab)), resolver: OmniboxResolver())
        #expect(!composing.handled)
        #expect(composing.effects.isEmpty)
    }

    @Test(arguments: [
        "cmux-nightly://stashed", "cmux-dev-preview://mac-screen", "https://cmux.com:443/deeplink/artifact?id=abc",
        "cmux-nightly:", "cmux://tab/", "cmux://apps/install?id=x", "cmux://user@tab/example",
        "cmux://tab:80/example", "?cmux://session/example", "cmux://tab/example?x=cmux-vnc://pair",
        "explain cmux://tab/example", "https://cmux.com/deeplink/artifact"
    ])
    func invalidAddressesCannotSearchOrLoad(_ text: String) {
        #expect(BrowserURLResolver.containsCmuxLink(text))
        #expect(BrowserURLResolver.cmuxLinkURL(text) == nil)
        #expect(OmniboxResolver().destination(for: text) == nil)
    }

    @Test func existingRoutes() {
        for text in ["cmux://mac-screen?device=d", "cmux://stashed", "cmux keyboard shortcuts", "anycmux://tab/example", "https://cmux.com/docs"] {
            #expect(!BrowserURLResolver.containsCmuxLink(text))
        }
        let path = "/tmp/demo with spaces.html"
        #expect(OmniboxResolver().destination(for: path)?.url == URL(fileURLWithPath: path))
    }
}
