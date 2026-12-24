public import WebKit

extension WebKitTab {
    /// A page to lay over this tab's own, with no storage: it sees no cookie of the tab's profile and adds nothing to
    /// its history. It is made by the engine the tab already runs in, so no caller picks one. The caller owns it
    /// and its navigation delegate.
    public func makeOverlayPage() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        return WebKitWebView(frame: .zero, configuration: configuration)
    }
}
