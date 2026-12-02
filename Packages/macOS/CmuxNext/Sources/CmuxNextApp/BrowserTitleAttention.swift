import CmuxNextDaemon
import CmuxNextDesign

/// The tab strip's attention dot for a background browser tab whose title
/// changes (cx-d0d.57), as Firefox marks one: a page that shows news in its
/// title ("(3) Inbox") gets the unread dot until the tab is viewed. Only a
/// change from a title already shown at the same URL counts, so a page's
/// first title (a tab opened in the background) marks nothing. Plain state,
/// read and written while the strip snapshot is built from the tab records;
/// a tab switch clears its mark through `viewed`, not by a new snapshot.
@MainActor
final class BrowserTitleAttention {
    /// The last title each background tab showed, with its URL.
    private var seen: [String: (url: String?, title: String)] = [:]
    private var marked: Set<String> = []
    /// Background tabs whose page loads now (`BrowserPageRequests.mountPage`) and has not named itself yet: the
    /// strip shows a stand-in title (the address or the link's text) first, and the page's own first title is not
    /// news. One per tab, gone at that first title or when the tab is shown.
    private var awaitingFirstTitle: Set<String> = []

    /// Background tab `key`'s page starts loading before it is shown: its first title marks nothing.
    func awaitsFirstTitle(_ key: String) { awaitingFirstTitle.insert(key) }

    /// Whether browser tab `tab` shows the attention dot; never while
    /// Settings hides attention on tabs. A title that comes while its live
    /// page in `cache` loads (a load or reload at the same URL) is the
    /// page's, not news; that state is read only when the title changed, so
    /// the snapshot does not follow every page state change.
    func marks(_ tab: TabModel, selected: Bool, in cache: TabContentCache) -> Bool {
        let key = tab.id
        guard DesignSettings.shared.attention.showsOnTab else {
            (seen[key], marked) = (nil, [])
            return false
        }
        guard !selected, !tab.titleText.isEmpty else {
            if selected { marked.remove(key); awaitingFirstTitle.remove(key) }
            seen[key] = nil
            return marked.contains(key)
        }
        if awaitingFirstTitle.contains(key) {
            // Until the page names itself, its titles are stand-ins (its address, its host).
            if !BrowserAddressTitle.isAddress(tab.titleText, of: tab.url) { awaitingFirstTitle.remove(key) }
        } else if let last = seen[key], last.url == tab.url, last.title != tab.titleText,
                  cache.existingBrowser(key)?.tab.state.isLoading != true { marked.insert(key) }
        seen[key] = (tab.url, tab.titleText)
        return marked.contains(key)
    }

    /// Tab `key` became the selected tab: its dot goes. True when it had one.
    func viewed(_ key: String) -> Bool {
        seen[key] = nil
        awaitingFirstTitle.remove(key)
        return marked.remove(key) != nil
    }
}
