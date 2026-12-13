import Foundation

/// Which pane hosts own a Chromium window, for one window at a time, and the fork's tab events that go to a
/// window's owners (`CEFRuntime.forkTabEvent`).
///
/// The meaning is `CEFPaneHost.owns(window:)` over `CEFRuntime.hosts`: window 0 names no host; a host owns the
/// window it recorded when its window came up (`.live`), and every window Chromium has one of its tabs in now (a
/// tab that `awaitsWindowMove` does not count). Asking Chromium for the window of each tab of every host
/// (`cmux_shim_tab_window_id`, one call per tab) made each tab event cost every pane's tabs: 8 to 12% of the main
/// thread while tabs opened and closed with 1,266 workspaces (2026-12-06). Here one window's answer reads only
/// that window's hosts and tabs.
///
/// The invariant the answer rests on: every browser of `CEFRuntime.tabsByBrowser` that Chromium has in window `w`
/// (`cmux_shim_tab_window_id`) is in `browsersIn[w]` or in `unseen`. It is kept by these events only:
/// - `recorded[w]` holds every host whose `window` is `.live(w)`: `CEFPaneHost.window`'s didSet reports every
///   write. An entry whose host left that state or `hosts` is skipped when read.
/// - `windowOf[b] == w` (and `b` in `browsersIn[w]`) is the window the fork's last `inserted` event of `b` named.
///   The fork sends a tab strip's events from its observer, at once, on the main thread; a move is a detach, then
///   an insert, so `b` leaves `w` with a `removed` event of `w` before it joins another window. That event, `b`'s
///   close and `w`'s destruction drop the entry. It is a hint, never a fact: Chromium's answer is read before a
///   host counts, so a stale entry can never add a host. A read never creates an entry.
/// - `unseen` holds every browser of `tabsByBrowser` with no `windowOf` entry (`registered`, `closed`, `removed`
///   and the destruction keep it): one in a window that sends no tab events (a window Chromium made outside cmux,
///   a popup window's first tab), between its creation and its insertion, or on a fork that sends none.
/// Only a host's tab can make the host an owner: `tabsByBrowser[b]` is the one tab whose browser is `b` (only
/// `register` gives a tab its browser; `handBrowserOver` and `browserDidClose` take it back). A host is in `hosts` when
/// `runtime.hosts[host.key] === host`: every writer of `hosts` stores a host under its own `key` (`host(for:)`, a
/// regroup, the spare window's take and give-back with `rekey`).
@MainActor
final class CEFWindowOwners {
    /// Its owner, which outlives it (the runtime lives for the rest of the process once started).
    private weak var runtime: CEFRuntime?
    /// Hosts by the window each recorded when it came up; weak, so a host dropped while live is not kept.
    private var recorded: [Int32: [ObjectIdentifier: WeakHost]] = [:]
    /// The window the fork last inserted each browser into, while it is there.
    private var windowOf: [Int32: Int32] = [:]
    private var browsersIn: [Int32: Set<Int32>] = [:]
    /// Registered browsers with no `windowOf` entry: their window is read from Chromium when asked.
    private var unseen: Set<Int32> = []

    init(runtime: CEFRuntime) {
        self.runtime = runtime
    }

    /// The hosts of `runtime.hosts` that own window `window` (the hosts `owns(window:)` is true for), in no set
    /// order (as `hosts.values` had none). Calls into Chromium only for a tab of this window, or a browser in
    /// `unseen`, whose host is not an owner already.
    func hosts(owning window: Int32) -> [CEFPaneHost] {
        guard window != 0, let runtime else { return [] }
        var owners: [CEFPaneHost] = []
        if let entries = recorded[window], entries.contains(where: { $0.value.host == nil }) {
            let live = entries.filter { $0.value.host != nil }
            recorded[window] = live.isEmpty ? nil : live
        }
        for host in recorded[window]?.values.compactMap(\.host) ?? [] where Self.recordedWindow(host.window) == window && runtime.hosts[host.key] === host {
            owners.append(host)
        }
        for browser in browsersIn[window, default: []].union(unseen) {
            guard let tab = runtime.tabsByBrowser[browser], tab.browserID == browser, !tab.awaitsWindowMove else { continue }
            let host = tab.host
            guard !owners.contains(where: { $0 === host }), runtime.hosts[host.key] === host, host.tabs.contains(where: { $0 === tab }),
                  runtime.shim?.tabWindowID(browser) == window else { continue }
            owners.append(host)
        }
        return owners
    }

    /// A fork tab event of `window`: Chromium's tab strips first, then what the window's owners get.
    func tabEvent(_ kind: CEFForkTabEvent, browser: Int32, window: Int32) {
        if kind == .inserted { place(browser, in: window) } else if kind == .removed { leave(browser) }
        guard let runtime else { return }
        switch kind {
        case .extensionActionsChanged, .inserted, .removed:
            if kind == .inserted { runtime.orphans.placeUnplaced(browser: browser, window: window) }
            // Only a tab whose actions may have changed reads them, the shown one at once (#32912).
            runtime.extensionActionReads.tabEvent(kind, tab: runtime.tabsByBrowser[browser]) { hosts(owning: window) }
            if kind == .extensionActionsChanged { runtime.extensionStores.refresh(window: window, browser: browser) }
        case .extensionsChanged:
            runtime.extensionStores.refresh(window: window, browser: browser)
        case .extensionPopupClosed:
            // `browser` is the window's active tab; the popup may have
            // opened from another tab of the same window.
            for tab in runtime.tabsByBrowser.values where tab.openExtensionPopup != nil || tab.browserID == browser {
                if tab.browserID == browser || tab.host.owns(window: window) { tab.extensionPopupClosed() }
            }
        case .sidePanelChanged:
            for host in hosts(owning: window) { host.visibleTab?.sidePanel.scheduleRefresh() }
        default:
            break
        }
    }

    /// Chromium destroyed window `window` (no tab is in it any more).
    func windowDestroyed(_ window: Int32) {
        for browser in browsersIn.removeValue(forKey: window) ?? [] {
            windowOf[browser] = nil
            markUnseenIfRegistered(browser)
        }
        let live = recorded[window]?.filter { entry in entry.value.host.map { Self.recordedWindow($0.window) == window } ?? false }
        recorded[window] = live?.isEmpty == false ? live : nil
    }

    /// The browsers the index keeps a window or an `unseen` entry for (`debug` and tests: a closed browser leaves none).
    var trackedBrowserCount: Int { windowOf.count + unseen.count }

    /// `browser` has a tab now (`CEFRuntime.register`).
    func registered(_ browser: Int32) {
        if windowOf[browser] == nil { unseen.insert(browser) }
    }

    /// Chromium closed `browser` (`CEFRuntime.browserClosed`).
    func closed(_ browser: Int32) {
        forget(browser)
        unseen.remove(browser)
    }

    /// `host.window` was written (its didSet); `old` is the state before.
    func recordedWindowChanged(_ host: CEFPaneHost, from old: CEFPaneHost.WindowState) {
        let id = ObjectIdentifier(host)
        let now = Self.recordedWindow(host.window)
        if let before = Self.recordedWindow(old), before != now {
            recorded[before]?[id] = nil
            if recorded[before]?.isEmpty == true { recorded[before] = nil }
        }
        if let now, now != 0 { recorded[now, default: [:]][id] = WeakHost(host: host) } // Window 0 names no host.
    }

    private static func recordedWindow(_ state: CEFPaneHost.WindowState) -> Int32? {
        if case .live(let window) = state { window } else { nil }
    }

    private func place(_ browser: Int32, in window: Int32) {
        guard browser != 0 else { return } // A tab strip's contents with no browser of cmux.
        forget(browser)
        guard window != 0 else { return markUnseenIfRegistered(browser) }
        windowOf[browser] = window
        browsersIn[window, default: []].insert(browser)
        unseen.remove(browser)
    }

    private func leave(_ browser: Int32) {
        forget(browser)
        markUnseenIfRegistered(browser)
    }

    private func markUnseenIfRegistered(_ browser: Int32) {
        if runtime?.tabsByBrowser[browser] != nil { unseen.insert(browser) }
    }

    private func forget(_ browser: Int32) {
        guard let window = windowOf.removeValue(forKey: browser) else { return }
        browsersIn[window]?.remove(browser)
        if browsersIn[window]?.isEmpty == true { browsersIn[window] = nil }
    }

    private struct WeakHost {
        weak var host: CEFPaneHost?
    }
}
