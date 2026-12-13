import AppKit
import WebKit

/// A hidden WebKit page is told it shows in the turn that shows it, as a Chromium page is (`CEFPaneHost.present`).
///
/// A tab that leaves its pane stays in the window, hidden (`BrowserPageArea.leave`, `PaneContentView.retire`), so
/// its page is `hidden` to WebKit. When it shows again AppKit tells the web view (`viewDidUnhide`), and WebKit only
/// notes that the page's visibility may have changed: it sends the page its new state later, from the main run
/// loop (after the open Core Animation transaction commits, or when the loop next idles), never in the turn. So the
/// page stayed `hidden` (no animation frames, throttled timers) through the rest of the switch's turn, the
/// main-thread work queued behind it, the window's layout and display, and the commit. In a bare window
/// (macOS 27.2, a page hidden 1 s, the main thread held 60 ms after the show, as a loaded app's is) the page's
/// `visibilitychange` came 62 ms after the show; told as below, in the show's turn.
///
/// `-[WKWebView _prepareForMoveToWindow:completionHandler:]` is the call a browser makes for a tab about to show
/// in a window: WebKit sends the page its state for that window at once and does not wait for the page. The web
/// view is in that window already, so nothing else changes: the view does not move, the main thread waits for no
/// frame, and what WebKit drew before the tab hid shows until the page's next frame. Checked on macOS 27.2: after
/// the call the page still hears a later hide, a show, and a move out of the window or into another one.
extension WebKitTab {
    // crash-allow: a string selector traps only when sent unanswered; `pageViewDidUnhide` checks responds(to:) first.
    static let showsInTurnSelector = NSSelectorFromString("_prepareForMoveToWindow:completionHandler:")

    private typealias Told = @convention(block) () -> Void
    private typealias Tell = @convention(c) (AnyObject, Selector, NSWindow, @escaping Told) -> Void

    /// The web view stopped being hidden (itself or a view above it) while in a window: its page hears it now.
    /// Nothing is sent for a closed tab, a view still hidden or in no window, a suspended page (WebKit raises on
    /// one; a shown tab is resumed before its view shows, `BrowserHibernation.tabDidShow`), or a WebKit without
    /// the call, where the page hears it as before.
    func pageViewDidUnhide() {
        guard !isClosed, let window = webView.window, !webView.isHiddenOrHasHiddenAncestor, !webView.cmuxIsSuspended,
              webView.responds(to: Self.showsInTurnSelector) else { return }
        let tell = unsafeBitCast(webView.method(for: Self.showsInTurnSelector), to: Tell.self)
        tell(webView, Self.showsInTurnSelector, window) {}
    }
}
