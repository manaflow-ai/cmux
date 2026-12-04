import AppKit

/// A focus ask a page kept while its cmux window was not on screen (``CEFTab/grantFocus(_:)``) or another window had the
/// keys (``CEFTab/grantPendingFocusIfShown()``): the page, which owns the ask (``CEFTab/pendingFocus``), and the window
/// it waits for.
struct CEFAskAwaitingWindow {
    /// What the ask waits for.
    enum Waits {
        /// `window` on screen, or its keys back (``CEFRuntime/windowBecameKey(_:)``).
        case window
        /// A page window of `window` coming in: the grant found none over the page's view (``CEFTab/grantFocus(_:)``). Not
        /// a kept ask: the page has no ``CEFTab/pendingFocus`` while it waits.
        case pageWindow
    }

    weak var tab: CEFTab?
    weak var window: NSWindow?
    var waits: Waits = .window
}
