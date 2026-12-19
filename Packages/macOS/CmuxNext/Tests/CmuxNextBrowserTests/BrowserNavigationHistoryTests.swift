import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Testing

/// The omnibar's arrows are actions on the tab currently shown by the chrome,
/// and their enabled state follows that tab's back/forward history.
@MainActor @Suite(.serialized, .closesItsWindows) struct BrowserNavigationHistoryTests {
    @Test func omnibarBackAndForwardFollowTheShownTabsHistory() async {
        let tab = ToolbarButtonsStateTests.chromiumTab([])
        let chrome = BrowserChromeView(tab: tab)
        let window = ToolbarButtonsStateTests.window(chrome)
        defer { window.close() }

        func buttons() async -> (back: Bool, forward: Bool) {
            await BrowserChromeSharedEdgeTests.settle()
            return (chrome.backButton.isEnabled, chrome.forwardButton.isEnabled)
        }

        #expect(await buttons() == (false, false))
        tab.load(URL(string: "https://example.org/first")!)
        tab.load(URL(string: "https://example.org/second")!)
        #expect(await buttons() == (true, false))

        chrome.backButton.performClick(nil)
        #expect(await buttons() == (true, true))
        chrome.forwardButton.performClick(nil)
        #expect(await buttons() == (true, false))
        #expect(tab.state.url == URL(string: "https://example.org/second"))
    }
}
