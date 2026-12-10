import WebKit

/// The page a link preview shows (CMUX-2260): a WebKit view in a private, in-memory store (no
/// cookies of the person's, nothing kept), made for a read and let go with its card. It is no tab: nothing it loads goes into history. It opens no window and downloads nothing,
/// and media waits for a click.
@MainActor
final class LinkPreviewPage: NSObject, WKNavigationDelegate, WKUIDelegate {
    private(set) lazy var view: WKWebView = {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // webview-allow: ephemeral non-persistent hover preview card with no cookies, history, or bridge; not a browser tab or cmux page
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: LinkPreviewCardView.size.width, height: LinkPreviewCardView.pageHeight),
                             configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.setAccessibilityLabel(Strings.linkPreviewPage)
        return view
    }()

    /// The address asked for last: a read of the same link again loads nothing.
    private(set) var shown: URL?

    func read(_ url: URL) {
        guard url != shown else { return }
        shown = url
        view.load(URLRequest(url: url))
    }

    /// Stops the page before it is let go.
    func stop() {
        guard shown != nil else { return }
        shown = nil
        view.stopLoading()
        view.loadHTMLString("", baseURL: nil)
    }

    /// Only what the page shows in place: a navigation to a new window or a download is refused.
    static func allows(targetsNewWindow: Bool, download: Bool) -> Bool { !targetsNewWindow && !download }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        Self.allows(targetsNewWindow: navigationAction.targetFrame == nil, download: navigationAction.shouldPerformDownload) ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        Self.allows(targetsNewWindow: false, download: !navigationResponse.canShowMIMEType) ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
}
