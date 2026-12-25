public import Foundation
public import WebKit

/// WebKit-specific automation seam (`WebKitTab` conforms in `CmuxNextBrowser`) so
/// `CmuxNextBrowserAutomation` and `CmuxNextBrowserHost` do not depend on `CmuxNextBrowser`.
@MainActor
public protocol BrowserAutomationWebKitTab: BrowserTab {
    var webView: WKWebView { get }
    var mainFrameStatuses: MainFrameStatuses { get }
    @discardableResult func resumeIfSuspended() -> Bool
    @discardableResult func startLoad(_ url: URL) -> BrowserNavigationID?
    @discardableResult func startGoBack() -> BrowserNavigationID?
    @discardableResult func startGoForward() -> BrowserNavigationID?
    @discardableResult func startReload() -> BrowserNavigationID?
    func observeNavigationEvents(_ handler: @escaping (BrowserNavigationEvent) -> Void) -> UUID
    func removeNavigationObserver(_ id: UUID)
}
