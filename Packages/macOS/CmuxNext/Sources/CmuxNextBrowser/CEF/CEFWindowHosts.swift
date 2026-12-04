/// Which pane hosts can own a Chromium window id, so a tab event finds its hosts without a walk of every host of the
/// session. The walk asked each host `owns(window:)`, and a host whose own window is another one read the window of each
/// of its tabs through the shim (`cmux_tab_window_id`): O(hosts x tabs) calls per event, and an extension action change
/// comes on every tab switch (bench after the first wave: 311 samples of `forkTabEvent` in one browser switch run, 267 of
/// them in `owns`).
///
/// Two parts, both changed only when a window or a tab comes or goes:
/// - the window each host made (``hostWindowChanged(_:from:to:)``, from `CEFPaneHost.window`);
/// - the window Chromium last put each browser in (``browserPlaced(_:in:)`` at its creation and at each tab insert,
///   ``browserRemoved(_:from:)``, ``browserClosed(_:)``).
///
/// A lookup reads the browser's host when it is asked, so a tab that moved to another host (a pane group, an agent's
/// lend) counts for that host. The candidates are a superset of the owners: each one still answers `owns(window:)`, and a
/// host whose own window is the event's answers without a shim call. A candidate is checked once per lookup.
final class CEFWindowHosts {
    /// Hosts by the window they made (one in practice; a list so a stale entry never hides a new one).
    private var made: [Int32: [WeakPaneHost]] = [:]
    /// Browsers by the window Chromium last put them in, and the reverse.
    private var browsersIn: [Int32: Set<Int32>] = [:]
    private var windowOf: [Int32: Int32] = [:]
    /// Hosts asked `owns(window:)` by lookups so far (`debug.cef`, tests): the work of the lookups, which grows with the
    /// hosts of one window, never with the hosts of the session.
    private(set) var checks = 0

    init() {}

    /// `host`'s window changed (``CEFPaneHost/window``).
    func hostWindowChanged(_ host: CEFPaneHost, from old: CEFPaneHost.WindowState, to new: CEFPaneHost.WindowState) {
        guard old != new else { return }
        if case .live(let window) = old {
            made[window]?.removeAll { $0.host == nil || $0.host === host }
            if made[window]?.isEmpty == true { made[window] = nil }
        }
        if case .live(let window) = new, window != 0 {
            var hosts = made[window, default: []]
            hosts.removeAll { $0.host == nil || $0.host === host }
            hosts.append(WeakPaneHost(host: host))
            made[window] = hosts
        }
    }

    /// Chromium put `browser` in `window` (its creation, a tab insert).
    func browserPlaced(_ browser: Int32, in window: Int32) {
        guard browser != 0, window != 0, windowOf[browser] != window else { return }
        forget(browser)
        windowOf[browser] = window
        browsersIn[window, default: []].insert(browser)
    }

    /// Chromium took `browser` out of `window` (a tab removed: closed or moving to another window).
    func browserRemoved(_ browser: Int32, from window: Int32) {
        guard windowOf[browser] == window else { return }
        forget(browser)
    }

    /// `browser` closed.
    func browserClosed(_ browser: Int32) {
        forget(browser)
    }

    private func forget(_ browser: Int32) {
        guard let window = windowOf.removeValue(forKey: browser) else { return }
        browsersIn[window]?.remove(browser)
        if browsersIn[window]?.isEmpty == true { browsersIn[window] = nil }
    }

    /// The hosts `runtime` holds that own `window` (`CEFPaneHost.owns(window:)`), as the walk of `runtime.hosts` found
    /// them; none for window 0. Order: the host that made the window first.
    func hosts(owning window: Int32, in runtime: CEFRuntime) -> [CEFPaneHost] {
        guard window != 0 else { return [] }
        var checked: Set<ObjectIdentifier> = []
        var owners: [CEFPaneHost] = []
        func consider(_ host: CEFPaneHost) {
            // Only a host the runtime holds, as the walk of `runtime.hosts` did.
            guard runtime.hosts[host.key] === host, checked.insert(ObjectIdentifier(host)).inserted else { return }
            checks += 1
            if host.owns(window: window) { owners.append(host) }
        }
        for entry in made[window] ?? [] {
            if let host = entry.host { consider(host) }
        }
        for browser in browsersIn[window] ?? [] {
            if let host = runtime.tabsByBrowser[browser]?.host { consider(host) }
        }
        return owners
    }
}

/// A host of ``CEFWindowHosts``; weak, so a host the runtime let go is never kept.
private struct WeakPaneHost {
    weak var host: CEFPaneHost?
}
