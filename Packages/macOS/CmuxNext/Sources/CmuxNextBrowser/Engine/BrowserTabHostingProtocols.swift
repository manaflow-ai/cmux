public import AppKit
public import Foundation

/// Tabs whose page is drawn above the host window (`.childWindow`
/// presentation) and therefore need to be told where native UI covers them.
public protocol BrowserOcclusionHosting: AnyObject {
    /// Rects in `contentView` coordinates where native UI (glass overlays,
    /// find bar, prompt bar) must show above the page. The page is masked
    /// there and mouse events go to the host window.
    var occlusionRects: [CGRect] { get set }
}

/// Occlusion hosts that also take rounded holes (`CEFTab`): native UI with
/// rounded corners (the find and prompt bars) leaves the page with its
/// corners, so the page shows around them.
protocol BrowserRoundedOcclusionHosting: BrowserOcclusionHosting {
    /// Rounded rects in `contentView` coordinates where native UI covers the
    /// page. The page is masked there and mouse events go to the host window.
    var roundedOcclusions: [CEFClipShape.RoundedRect] { get set }
}

/// Tabs that expose Chrome extension toolbar actions. `BrowserChromeView`
/// fills its `extensionSlot` from this automatically.
public protocol BrowserExtensionActionHosting: AnyObject, Observable {
    /// Current actions, observable.
    var extensionActions: [CEFExtensionAction] { get }
    /// The extension whose action popup is open, observable (nil when none).
    var openExtensionPopup: String? { get }
    /// False hides the Extensions button (a mock page without extensions).
    var showsExtensionToolbar: Bool { get }
    /// Where the chrome shows `id`'s action: its toolbar button, or the
    /// Extensions button when the action is not visible, in `contentView`
    /// coordinates. Set by the chrome that binds the tab.
    var extensionActionAnchor: ((String) -> CGRect?)? { get set }
    /// Performs the action (popup, `onClicked`). `anchor` is the button's
    /// rect in `contentView` coordinates; the popup opens below its top edge.
    func runExtensionAction(_ id: String, anchor: CGRect)
    /// Closes any open action popup of this tab's window.
    func hideExtensionPopups()
    /// Shows Chromium's action menu (pin, options, remove, site access) at
    /// a point in screen coordinates.
    func showExtensionActionMenu(_ id: String, atScreenPoint point: CGPoint)
    /// The installed extensions of the tab's profile, with management calls.
    var extensionStore: BrowserExtensionStore { get }
}

extension BrowserExtensionActionHosting {
    public var showsExtensionToolbar: Bool { true }

    /// Runs `id`'s action anchored where the chrome shows it (a shortcut,
    /// the palette, the CLI or the Extensions menu).
    public func requestExtensionAction(_ id: String) {
        runExtensionAction(id, anchor: extensionActionAnchor?(id) ?? CGRect(x: 0, y: 0, width: 1, height: 1))
    }
}


/// Tabs whose page runs its `beforeunload` before a person closes the tab
/// (Chrome: "Leave site?"). The tab and its view stay until the engine
/// closes the page, which then asks for its tab's close (`.close`); when the
/// person stays, nothing closes. Automation closes and quit never ask.
public protocol BrowserUserClosing: AnyObject {
    /// Starts a person's close. False: nothing can refuse it, close the tab
    /// now. True: the page decides; the caller keeps the tab.
    func beginUserClose() -> Bool
}

extension BrowserTab {
    /// ``BrowserUserClosing/beginUserClose()`` for a page that can refuse a
    /// person's close; false (close now) for every other page.
    public func pageDecidesUserClose() -> Bool {
        (self as? any BrowserUserClosing)?.beginUserClose() ?? false
    }
}

/// Pages that are no engine's page but whose address bar still opens Chromium's own pages
/// (`chrome://version`, `chrome://downloads`): the New Tab page. Its commit opens a new tab,
/// and the open rule (`BrowserOpenPlan`, cmux-window-rules `browser_open`) puts a Chromium
/// internal page in a Chromium tab, so the bar must not search the address instead.
public protocol BrowserChromiumPageOpening: AnyObject {}

extension BrowserTab {
    /// Whether the tab's address bar loads `chrome://` WebUI and `chrome-extension://` pages
    /// (`AddressBarView.allowsChromiumSchemes`): a Chromium tab, or a page that opens them in one
    /// (``BrowserChromiumPageOpening``). Elsewhere they search, as WebKit cannot show them.
    public var opensChromiumPages: Bool {
        engineKind == .cef || self is any BrowserChromiumPageOpening
    }
}

/// Tabs whose engine reports a hung page and lets the user choose ("Page
/// unresponsive": Wait or Exit page).
public protocol BrowserHangAnswering: AnyObject {
    /// `terminate` false waits (the engine restarts its hang timer); true
    /// ends the page's process, which shows the sad tab.
    func answerUnresponsivePage(terminate: Bool)
}

/// Tabs whose page can freeze while hidden (Chromium's page lifecycle
/// `frozen` state): timers, tasks and rendering stop, memory and state stay.
/// Hidden-page power saving (`BrowserHibernation`) uses it; WebKit throttles
/// hidden pages itself.
public protocol BrowserFreezing: AnyObject {
    /// Freezes or thaws the page. The request leaves before this returns, so a
    /// call made after a thaw runs on a live page. A closed page ignores it.
    /// - Returns: False when nothing changed: the page is closed, or (freezing) the engine still
    ///   counts it visible (`WebContents::SetPageFrozen` freezes hidden pages only).
    @discardableResult
    func setFrozen(_ frozen: Bool) -> Bool

    /// True when a freeze would cost the page events it cannot get back: an enabled extension can run
    /// its scripts in the page, and a port disconnect its service worker sends while the page is frozen
    /// never reaches the page (its old content scripts stay live beside the ones the restarted worker
    /// injects). Such a page stays awake; it can still hibernate, which reloads it.
    @MainActor var freezeDropsExtensionEvents: Bool { get }
}

public extension BrowserFreezing {
    /// No extension runs in the page (WebKit pages, cmux pages).
    @MainActor var freezeDropsExtensionEvents: Bool { false }
}

/// A freezing engine that also says whether its page is frozen now, and what became of a frozen page
/// (WebKit: `WebKitTab+Freeze`). A WebKit page suspended when its web process ends stays suspended for good
/// and raises on every later call, so the host replaces it (`BrowserHibernation` discards it into a
/// hibernated placeholder, restored in a new page when shown).
public protocol BrowserFreezeReporting: BrowserFreezing {
    /// Frozen now. A command that had to run (a load, a stop, a zoom, a media command) thaws the page outside the host.
    var isFrozen: Bool { get }
    /// Called when the frozen page woke or was lost (``BrowserFrozenPageChange``).
    var onFrozenPageChange: (@MainActor (BrowserFrozenPageChange) -> Void)? { get set }
}

/// What became of a frozen page (``BrowserFreezeReporting/onFrozenPageChange``).
public enum BrowserFrozenPageChange: Sendable {
    /// It runs again: a command woke it (Play from Now Playing, a load, a zoom), or the host thawed it. A host
    /// that still counts it frozen may freeze it again later: nothing else tells it the page woke
    /// (https://github.com/manaflow-ai/cmux/issues/51079).
    case woke
    /// Its process ended while it was frozen: it can never run again.
    case lost
}
