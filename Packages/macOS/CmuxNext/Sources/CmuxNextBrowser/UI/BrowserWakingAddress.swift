import Foundation

/// Resolves the address and trailing omnibar controls while a woken or recreated page still reports no live load.
@MainActor
enum BrowserWakingAddress {
    /// True while a woken or recreated page has no committed live load yet: none, a blank or New Tab page,
    /// Chromium's placeholder navigation, or its initial `.addressPending` / `.provisional` load of the held URL
    /// before its first commit (while `state.security` is still `.none` and would flash `Not secure` away).
    nonisolated static func holds(_ live: BrowserTabState, holding held: BrowserTabState) -> Bool {
        if isWakingAddress(live) { return true }
        return (live.phase == .idle || live.phase == .provisional) && live.commits == 0 && live.loadError == nil
            && live.processExit == nil && live.url == held.url
    }

    /// True while a woken page has no address of its own yet: none, a blank or New Tab page, or
    /// Chromium's placeholder navigation, and no failed load whose address the omnibar shows.
    nonisolated static func isWakingAddress(_ state: BrowserTabState) -> Bool {
        if state.processExit == nil, state.loadError?.failingURL != nil { return false }
        guard let url = state.url else { return true }
        if BrowserNewTabPage.isNewTabPage(url) { return true }
        return url.scheme?.lowercased() == "chrome" && url.host()?.lowercased() == "ignore"
    }

    /// The state the omnibar and its trailing controls show for `live` while `held` is active.
    nonisolated static func shownState(for live: BrowserTabState, holding held: BrowserTabState?) -> BrowserTabState {
        guard let held, holds(live, holding: held) else { return live }
        return held
    }

    /// Whether `url` is a page Annotate Page can annotate (`http`, `https`, `file`).
    nonisolated static func canAnnotate(_ url: URL?) -> Bool {
        guard let scheme = url?.scheme?.lowercased() else { return false }
        return ["http", "https", "file"].contains(scheme)
    }

    /// Syncs Annotate Page availability for `tab` using `chrome`'s held waking address.
    static func syncAnnotatePage(on chrome: BrowserChromeView, tab: any BrowserTab, designMode: Bool? = nil) {
        let shown = shownState(for: tab.state, holding: chrome.wakingAddress)
        let url = BrowserChromeView.omnibarURL(for: shown)
        chrome.addressBar.setAnnotatePage(available: canAnnotate(url), on: designMode ?? chrome.addressBar.annotateButton.isOn)
    }

    /// Syncs Annotate Page, machine badge, and Cloud egress switch for the state `chrome` just rendered.
    static func syncTrailingControls(on chrome: BrowserChromeView, shown: BrowserTabState) {
        let url = BrowserChromeView.omnibarURL(for: shown)
        chrome.addressBar.setAnnotatePage(available: canAnnotate(url), on: chrome.addressBar.annotateButton.isOn)
        chrome.updateMachineBadge(for: shown)
    }
}
