public import AppKit

/// Helpers that keep browser chrome and Chromium content consistent across `PanePaintHold`
/// without growing `BrowserChromeView` or `CEFTab`.
@MainActor
public struct BrowserPaintHoldSupport {
    public init() {}
    /// True when `chrome` currently displays live pixels that can serve as an outgoing
    /// `PanePaintHold` cover (not awaiting a tab, not a blank deferred placeholder, and not
    /// a closed/detached Chromium tab).
    public static func hasLiveContent(_ chrome: BrowserChromeView) -> Bool {
        if chrome.isAwaitingTab { return false }
        if let deferred = chrome.tab as? DeferredBrowserTab, deferred.state.url == nil { return false }
        if let cef = chrome.tab as? CEFTab {
            return !cef.isClosed && !cef.isContentHidden && cef.browserID != nil && cef.host.visibleTab === cef
                && !cef.host.hostView.isHidden && cef.host.hostView.superview != nil
        }
        if let mock = chrome.tab as? MockBrowserTab, mock.isContentHidden { return false }
        return true
    }
}
