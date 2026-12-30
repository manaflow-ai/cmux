public import AppKit
public import CmuxNextBrowserCore
public import Foundation
public import WebKit

/// A page laid over a ``WebKitTab``'s own, in the same engine and with no storage: it sees no cookie of the tab's
/// profile and adds nothing to its history. The caller owns it and its navigation delegate.
@MainActor
public struct WebKitOverlayPage {
    public init() {}
    public static func make() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        return WebKitWebView(frame: .zero, configuration: configuration)
    }
}

extension WebKitTab: BrowserWebKitOverlayTab { public var overlayHostView: NSView { webView }; public func makeOverlayWebView() -> WKWebView { WebKitOverlayPage.make() }; public func blocksOverlayURL(_ url: URL) -> Bool { BrowserURLFilter.blocks(url, in: self) } }
