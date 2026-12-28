public import AppKit
public import Foundation
public import WebKit

/// A WebKit browser tab that can host a nonpersistent overlay `WKWebView` above its page
/// (such as onboarding's splash homepage preview) while honoring its managed URL filter.
@MainActor
public protocol BrowserWebKitOverlayTab: BrowserTab {
    var overlayHostView: NSView { get }
    func makeOverlayWebView() -> WKWebView
    func blocksOverlayURL(_ url: URL) -> Bool
    func applyEmulation(_ emulation: BrowserEmulation?)
}
