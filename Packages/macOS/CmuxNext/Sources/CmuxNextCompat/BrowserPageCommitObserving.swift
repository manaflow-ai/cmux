public import Foundation

/// Minimal seam for observing main-frame page commits on a tab's chrome state (`BrowserChromeTabState`)
/// without coupling `CmuxNextBrowserTabs` to `CmuxNextBrowser`.
@MainActor
public protocol BrowserPageCommitObserving: AnyObject {
    var onPageCommitted: ((URL) -> Void)? { get set }
}
