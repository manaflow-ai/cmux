import AppKit
import CmuxNextDaemon
import CmuxNextIcons
import CmuxNextPages
import CmuxNextTabs

typealias InternalPageID = CmuxNextPages.InternalPageID
typealias LocalPageTab = CmuxNextPages.LocalPageTab

/// What a page tells the shell. The provider is the page's owner: it keeps
/// the page model (one per app is usual) and makes one view per tab.
@MainActor
protocol InternalPageProvider: AnyObject {
    var page: InternalPageID { get }
    /// The tab title (localized).
    var title: String { get }
    /// SF Symbol of the tab, drawn when `icon` is nil.
    var symbol: String { get }
    /// The tab's cmux icon. Default: nil.
    var icon: IconName? { get }
    /// A new view for the tab `key` (called once per tab, on first show).
    /// `window` is the main window the tab opens in, for its theme scope.
    func makeView(for key: String, in window: WindowController?) -> NSView
    /// The tab `key` closed: its view is gone.
    func tabClosed(_ key: String)
    /// The title of tab `key`, for a page whose tabs show different things
    /// (a diff tab names its folder). Default: ``title``.
    func title(for key: String) -> String
    /// The page history of tab `key` (``PageHistory``), for a page with
    /// sub-views. Default: none.
    func history(for key: String) -> (any PageHistory)?
    /// What tab `key` shows (a viewer's file or folder), kept as its store
    /// tab's route (`page-tab-route-v1`) so a reopened or relaunched tab
    /// shows it again (reopen-closed.md 3.0). Default: nil.
    func route(for key: String) -> String?
    /// A store tab came back with `route` (Reopen Closed, relaunch): tab
    /// `key` shows it, set up before its first view. The route comes from the
    /// daemon, so a provider treats it like an open it did not choose (an
    /// agent's open). Default: nothing.
    func restore(_ route: String, for key: String)
    func restore(_ route: String, for key: String, in store: DaemonStore, local: Bool) // `store` kept the route; default: only this Mac's (`local`)
    /// The title of a store tab known only by its `route` (restored, not yet
    /// shown, so it has no key): nil uses ``title``. Default: nil.
    func title(forRoute route: String) -> String?
    func title(forRoute route: String, local: Bool) -> String?
    /// A native bar shown above tab `key`'s view (the Markdown omnibar),
    /// asked once right after ``makeView(for:in:)``. Default: none.
    func makeTopBar(for key: String) -> NSView?
    /// Tab `key`'s own icon, in place of the page's (an any-content pane's helper app). Default: none.
    func tabImage(for key: String) -> TabImage?
    func badgeCount(for key: String) -> Int? // a helper app's badge; default none
    /// Whether hidden tab `key`'s view may be released while idle to reclaim web renderer memory,
    /// to be recreated cleanly by ``makeView(for:in:)`` when shown again. Default: `false`.
    func canHibernateView(for key: String) -> Bool
    /// Releases hidden tab `key`'s view while keeping its tab identity and route so the next
    /// ``makeView(for:in:)`` rebuilds it cleanly. Default: `tabClosed(key)`.
    func releaseViewForHibernation(_ key: String)
}

extension InternalPageProvider {
    var icon: IconName? { nil }
    func tabClosed(_ key: String) {}
    func title(for key: String) -> String { title }
    func history(for key: String) -> (any PageHistory)? { nil }
    func route(for key: String) -> String? { nil }
    func restore(_ route: String, for key: String) {}
    func restore(_ route: String, for key: String, in store: DaemonStore, local: Bool) { if local { restore(route, for: key) } }
    func title(forRoute route: String) -> String? { nil }
    func title(forRoute route: String, local: Bool) -> String? { title(forRoute: route) } // `local`: the route is this Mac's daemon's
    func makeTopBar(for key: String) -> NSView? { nil }
    func tabImage(for key: String) -> TabImage? { nil }
    func badgeCount(for key: String) -> Int? { nil }
    func canHibernateView(for key: String) -> Bool { false }
    func releaseViewForHibernation(_ key: String) { tabClosed(key) }
}
