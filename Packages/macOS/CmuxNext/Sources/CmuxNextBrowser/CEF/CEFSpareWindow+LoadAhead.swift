import CmuxNextWakeups
import Foundation

/// A new tab's first navigation starts in the turn that shows the tab, before that turn's frame.
///
/// A tab shown before its browser exists gets it once the turn's frame is committed (`CEFPaneHost.createAfterCommit`):
/// joining a Chromium window holds the main thread, and the tab's toolbar must be in the frame of the key that asked
/// for it. Its address was loaded only then, so the request left after the whole turn, its commit and the join: at 30
/// workspaces a new tab's request reached the server at 68 ms where Chrome's did at 16 (tab-content bench, 2026-12-07).
/// The waiting spare page is a live browser already. So the page loads the tab's address where it waits, in the
/// spare window, as soon as the pane shows the tab (`CEFPaneHost.present`): Chromium's network service takes the
/// request while the rest of the turn runs. After the commit the tab takes that same page as before (`takePage`,
/// `CEFPaneHost.joinSparePage`): it moves into the pane's window, becomes the active tab and is registered as the
/// tab's browser; only the load is not sent again. Nothing about the tab or its host changes before that join, so
/// what the pane draws in the key's frame is what it drew before.
///
/// Until the join the page belongs to no tab: its display events (load state, address, title) are kept as an adopted
/// tab's are (`CEFOrphanTabs.keepEarly`) and the tab replays them when it takes the page.
extension CEFSpareWindow {
    /// Whether `tab`, which `host` shows, may take a spare page (`takePage`): a tab the person sees and no agent
    /// drives, of the default profile's own store, with no history to restore, in a pane's host.
    func gives(_ tab: CEFTab, in host: CEFPaneHost) -> Bool {
        host.visibleTab === tab && !tab.isAgentDriven && !tab.awaitsWindowMove && tab.pendingRestore == nil
            && tab.machineStore == nil && host.key.profile == .default && host.key.machineKey == nil
            && !host.key.offTheRecord && !host.holdsOwnTab && !host.isSpare
    }

    /// Loads `tab`'s address in the waiting spare page now, when `host`'s creation of the tab's browser after this
    /// turn's frame will take that page: the host's window is live (the tab joins it, `addToWindow`, and takes no placeholder's browser), the tab may
    /// take the page and has an address, and the page waits blank in its own window. True when the load was sent.
    @discardableResult
    func loadAhead(for tab: CEFTab, in host: CEFPaneHost) -> Bool {
        let runtime = host.runtime
        guard Self.makesPages, host.isLive, !host.adoptablePlaceholder, host.tabs.contains(where: { $0.browserID != nil }), runtime.acceptsNewBrowsers,
              tab.browserID == nil, !tab.isCreationPending, !tab.isClosed, gives(tab, in: host),
              let address = tab.pendingURL, var page, page.ahead == nil, !page.loaded, let shim = runtime.shim,
              Self.isInItsWindow(page.browser, host: page.host, shim: shim) else { return false }
        let url = CEFAgentURLGuard.creationURL(address, agentDriven: false)
        page.freeze.thaw(page.browser, runtime: runtime)
        page.ahead = (ObjectIdentifier(tab), url, ObjectIdentifier(host))
        self.page = page
        runtime.orphans.keepEarlyEvents(of: page.browser)
        shim.loadURL(page.browser, url)
        // After the host made its browsers (`createDeferred`, registered before this): a page no tab took closes.
        AfterFrameCommit().run { [weak self, weak host] in if let host { self?.closeAheadLeft(by: host) } }
        #if DEBUG || CMUX_BENCH_HOOKS
        runtime.benchMarks.point("cef.load_ahead")
        #endif
        return true
    }

    /// `host` made the browsers of the tabs it showed before this turn's frame (`CEFPaneHost.createDeferred`), or
    /// that frame is committed. A page still loading ahead for one of them was not taken: its tab closed first, or
    /// its browser could not be made now. No tab will take it, so it closes, never to load on unseen; the next idle
    /// moment makes the next page.
    func closeAheadLeft(by host: CEFPaneHost) {
        guard let page, page.ahead?.host == ObjectIdentifier(host) else { return }
        self.page = nil
        host.runtime.shim?.close(page.browser)
        if host.runtime.acceptsNewBrowsers { onNeeded?() }
    }
}
