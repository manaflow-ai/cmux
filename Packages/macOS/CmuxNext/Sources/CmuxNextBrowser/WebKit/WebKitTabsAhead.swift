public import CmuxNextCompat
public import Foundation; public import CmuxNextWakeups

/// A person's new WebKit tab starts its first navigation in the key's own turn.
///
/// The app shows a new tab's toolbar row in the key's frame and asks for the tab's page again once that frame is
/// committed. The page was made only then, and its first load waited for one more commit (`makeWebKitTab`'s
/// `loadsAfter`), so the request reached the server at 121 ms where Chrome's did at 16 (tab-content bench, 30
/// workspaces, 2026-12-07). WebKit needs no view in a window to load: the page is made when the app first asks
/// (`WebKitEngine.makeTabAhead`), its load starts at once, and the app takes this same page after the frame
/// (`takeTabAhead`). What the pane draws in the key's frame is what it drew before.
///
/// WebKit sends the request only once the app's main thread answered the page's navigation policy
/// (`WKNavigationDelegate.webView(_:decidePolicyFor:decisionHandler:)`), which it can do after the key's turn at the
/// earliest: the web content process does its part of the load beside the rest of the turn instead of after it.
@MainActor final class WebKitTabsAhead {
    /// The tabs made ahead, by id, until the app takes them or closes them.
    var tabs: [BrowserTabID: WebKitTab] = [:]
}

extension WebKitEngine {
    /// Makes tab `id`'s page on `url` now and starts its load, for a tab whose pane takes the page after this
    /// turn's frame. Once per id: a tab that already waits keeps its page.
    public func makeTabAhead(id: BrowserTabID, profile: BrowserProfileID = .default, url: URL) {
        guard tabsAhead.tabs[id] == nil else { return }
        tabsAhead.tabs[id] = makeWebKitTab(id: id, profile: profile, initialURL: url)
    }

    /// The page waiting for tab `id`, if one was made ahead.
    public func tabAhead(_ id: BrowserTabID) -> WebKitTab? { tabsAhead.tabs[id] }

    /// The page made ahead for tab `id`, once: the caller shows it, or closes it with its tab.
    public func takeTabAhead(_ id: BrowserTabID) -> WebKitTab? { tabsAhead.tabs.removeValue(forKey: id) }
}
