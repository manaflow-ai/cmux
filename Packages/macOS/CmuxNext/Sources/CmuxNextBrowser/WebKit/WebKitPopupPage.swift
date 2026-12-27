import WebKit

/// The page a script's `window.open` gets.
@MainActor enum WebKitPopupPage {
    /// Nil when the host closed `child` at once, with nowhere to show it. A closed page has no delegate to judge its
    /// link, and WebKit would hand an app's link (a sign-in callback) to macOS: the popup is blocked instead.
    static func view(of child: WebKitTab) -> WKWebView? {
        child.isClosed ? nil : child.webView
    }
}
