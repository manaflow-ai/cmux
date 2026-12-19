import WebKit

/// One frame for a page's change and the app's own. A native view hands a place over to the page (or
/// takes it back) with no frame that shows both or neither.
@MainActor
public struct PageFrameHandoff {
    public init() {}
    /// Runs `script` in `page`, then `body` in the main-thread turn that puts the page's next frame, with
    /// the script's changes, into the window (WebKit's next presentation update). What `body` changes in
    /// the app's own layers lands on screen in the same frame as the page's change. At once when the page
    /// is gone or is a Chromium page.
    public static func evaluate(_ script: String, in page: PageWebView, thenWithItsFrame body: @escaping () -> Void) {
        page.evaluate(script)
        guard page.chromiumSession == nil, let webView = page.webViewIfLoaded else { return body() }
        WebViewSwap.afterPresentationUpdate(of: webView, body)
    }
}
