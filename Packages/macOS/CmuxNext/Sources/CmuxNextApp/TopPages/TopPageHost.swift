import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextHibernation
import CmuxNextHomeEngine
import CmuxNextPages
import CmuxNextWakeups
import os

/// One window's top pages: one view per route, made on first show and kept
/// while warm so switching between a workspace and a top page stays instant.
/// Hidden web top pages (`.page(id)` whose provider opts into hibernation) are
/// reaped after idle timeout, beyond the warm cap, or under memory pressure
/// (``HiddenInternalPages``); opening the route again makes a fresh view.
/// Classic `.home` (`TopHomePageView`) is never hibernated so its draft stays.
@MainActor
final class TopPageHost: HiddenInternalPagesHost {
    private weak var services: AppServices?
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.hibernation")
    private let deadline: any WorkspaceHibernationDeadline
    var now: () -> ContinuousClock.Instant = { .now }

    private(set) var views: [TopPageRoute: NSView] = [:]
    /// The provider key of each internal page view (a `LocalPageTab` key,
    /// so providers that read the key keep working).
    private var keys: [TopPageRoute: String] = [:]
    /// The top page route currently shown in this window, if any.
    private(set) var shownRoute: TopPageRoute?

    lazy var hibernation: HiddenInternalPages<TopPageHost> = HiddenInternalPages(
        host: self,
        deadline: deadline,
        warmCapacity: 2
    )

    init(services: AppServices, deadline: any WorkspaceHibernationDeadline = DemandTimer(owner: "top-page-hibernation")) {
        self.services = services
        self.deadline = deadline
    }

    /// The page's view, made on first show; nil when no provider serves the route.
    func view(for route: TopPageRoute, in window: WindowController) -> NSView? {
        guard let services else { return nil }
        if let view = views[route] { return view }
        let view: NSView
        switch route {
        case .home:
            // The docked Home (cx-ebm.59.5) is the home workspace itself; only classic Home is a top page.
            guard HomeDock.classic else { return nil }
            view = TopHomePageView(services: services, windowKey: { [weak window] in window?.state.id ?? "" })
        case .page(let id):
            guard let provider = TopPages.provider(id, services: services) else { return nil }
            let key = LocalPageTab.makeKey(id)
            keys[route] = key
            let content = provider.makeView(for: key, in: window)
            let page = InternalPageView(key: key, page: id, content: content, topBar: provider.makeTopBar(for: key))
            page.navigate = services.pages.navigate
            view = page
        }
        views[route] = view
        return view
    }

    /// Records that `route` is now shown in this window (any previously shown `.page` begins its idle clock).
    func noteShown(_ route: TopPageRoute) {
        let previous = shownRoute
        shownRoute = route
        if let previous, previous != route, case .page(let id) = previous {
            hibernation.pageVisibility(id.rawValue, visible: false)
        }
        if case .page(let id) = route {
            hibernation.pageVisibility(id.rawValue, visible: true)
        }
    }

    /// Records that this window left its top page for a workspace.
    func noteAllHidden() {
        guard let previous = shownRoute else { return }
        shownRoute = nil
        if case .page(let id) = previous {
            hibernation.pageVisibility(id.rawValue, visible: false)
        }
    }

    /// Updates memory pressure for hidden top-page reaping.
    func pressureDidChange(_ level: MemoryPressureLevel) {
        hibernation.update(pressure: level)
    }

    /// The provider key of `route`'s view, once made.
    func key(for route: TopPageRoute) -> String? { keys[route] }

    /// The page's title for the titlebar.
    func title(for route: TopPageRoute) -> String {
        switch route {
        case .home: HomeStrings.title
        case .page(let id): services?.pages.provider(id)?.title ?? ""
        }
    }

    /// Gives the page's primary input the keyboard (Home: the message box;
    /// a React page: its web content).
    func focus(_ route: TopPageRoute, in window: NSWindow?) {
        switch views[route] {
        case let home as TopHomePageView: home.focusPrimaryInput()
        case let page as InternalPageView: FocusRoute(.system, "a top page's input").moveKeyboard(in: window, to: page.focusTarget)
        default: break
        }
    }

    /// Retires a finished page after leaving it; opening its route again makes a fresh view.
    func close(_ route: TopPageRoute) {
        if shownRoute == route { shownRoute = nil }
        if case .page(let id) = route { hibernation.forget(id.rawValue) }
        guard let view = views.removeValue(forKey: route) else { return }
        if let page = view as? InternalPageView { page.removeFromSuperviewDetachingSubviews() } else { view.removeFromSuperview() } // not in a dealloc
        // The key goes first, so the provider no longer counts this page as open (`pageIsOpen`).
        if case .page(let id) = route, let key = keys.removeValue(forKey: route) { services?.pages.provider(id)?.tabClosed(key) }
    }

    /// Hibernates a hidden `.page` route, closing its web view so its renderer exits while allowing
    /// the route to recreate a fresh view on next open.
    @discardableResult
    func hibernate(_ route: TopPageRoute, cause: String) -> Bool {
        guard route != shownRoute, case .page(let id) = route,
              let page = views[route] as? InternalPageView,
              !(page.window != nil && !page.isHiddenOrHasHiddenAncestor),
              let key = keys[route],
              let provider = services?.pages.provider(id),
              provider.canHibernateView(for: key) else { return false }
        views.removeValue(forKey: route)
        keys.removeValue(forKey: route)
        page.removeFromSuperviewDetachingSubviews()
        provider.releaseViewForHibernation(key)
        (page.content as? PageWebView)?.close()
        logger.notice("hibernated top page \(id.rawValue, privacy: .public) cause=\(cause, privacy: .public); it is built again when shown")
        return true
    }

    /// The window closed: every page view goes, and providers forget them.
    func teardown() {
        hibernation.stop()
        shownRoute = nil
        for route in Array(views.keys) { close(route) }
    }

    // MARK: HiddenInternalPagesHost

    func hiddenInternalPageKeys() -> [String] {
        views.keys.compactMap { route in
            if case .page(let id) = route { return id.rawValue }
            return nil
        }
    }

    func internalPageIsVisible(_ key: String) -> Bool {
        let route = TopPageRoute.page(InternalPageID(rawValue: key))
        if shownRoute == route { return true }
        if let page = views[route], page.window != nil, !page.isHiddenOrHasHiddenAncestor { return true }
        return false
    }

    func internalPageMayHibernate(_ key: String) -> Bool {
        let id = InternalPageID(rawValue: key)
        let route = TopPageRoute.page(id)
        guard route != shownRoute, let page = views[route] as? InternalPageView,
              !(page.window != nil && !page.isHiddenOrHasHiddenAncestor),
              let providerKey = keys[route],
              let provider = services?.pages.provider(id) else { return false }
        return provider.canHibernateView(for: providerKey)
    }

    func internalPageClock() -> ContinuousClock.Instant { now() }

    func releaseInternalPage(_ key: String, cause: String) {
        hibernate(.page(InternalPageID(rawValue: key)), cause: cause)
    }
}
