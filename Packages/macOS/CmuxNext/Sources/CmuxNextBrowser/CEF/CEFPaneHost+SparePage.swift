import CmuxNextWakeups
import Foundation

/// How a tab joins this host's live Chromium window (`addToWindow`): it takes the spare page made
/// ahead (`CEFSpareWindow`), else Chromium makes its browser now (`tab_add`). Chromium's UI thread is
/// cmux's main thread, and `tab_add` held it about 12 ms per new tab (p50, `cef.tab_add`; fleet job
/// b1bf9573), 99 % of it Chromium's own, before the page's first frame: as Chrome on Android's
/// WarmupManager keeps a spare WebContents outside the tab model, the page is made at an idle moment.
extension CEFPaneHost {
    /// Chromium makes `tab`'s browser in this window now; its OnAfterCreated runs before it returns
    /// (`tabBeingAdded`). The new browser, or 0.
    func tabAdd(_ tab: CEFTab, anchor: Int32, activates: Bool) -> Int32 {
        guard let shim = runtime.shim else { return 0 }
        runtime.tabBeingAdded = tab
        defer { runtime.tabBeingAdded = nil }
        let add = { shim.tabAdd(anchor, tab.takeInitialURLString(), -1, activates ? 1 : 0) }
        #if DEBUG || CMUX_BENCH_HOOKS
        return runtime.benchMarks.span("cef.tab_add", add)
        #else
        return add()
        #endif
    }

    /// The first page to join the cmux pages' window takes its placeholder's browser as its own
    /// (`adoptablePlaceholder`): no `tab_add`, so no new Chromium browser is made on the page's open. That
    /// call held the main thread 2.1 s and 4.6 s in Leo's NIGHTLY at 2-4 % CPU, blocked on page-ins in
    /// Chromium's new-browser setup (cmuxterm-hq#27488), as the spare page's did (`CEFSpareWindow.stallBudget`).
    /// The browser was made with no URL when the window was (no history entry before the page's own,
    /// as a spare page), and is the window's only and active tab; it thaws, is registered as `tab`'s, and
    /// loads the tab's address as its first navigation. The placeholder tab closes without closing it.
    /// Nil: no such placeholder, or `tab` restores history (the caller makes its browser as before).
    func adoptPlaceholder(_ tab: CEFTab) -> Int32? {
        guard adoptablePlaceholder, !isSpare, !holdsOwnTab, let blank = placeholder, blank !== tab, !blank.isClosed,
              let browser = blank.browserID, tab.pendingRestore == nil, tab.browserID == nil,
              let shim = runtime.shim, shim.tabWindowID(browser) != 0 else { return nil }
        adoptablePlaceholder = false
        placeholder = nil
        // An agent-driven tab defers its creation URL to `loadAfterAttach` so the shim guard is set before it loads
        // (`takeInitialURLString`). Here the placeholder is frozen until `thaw()` answers, so move `loadAfterAttach`
        // into the post-thaw load: `attach` still applies the shim guard first, and the URL loads only after thaw
        // (with the `adoptedCommitCheck` safety net).
        let creationURL = tab.takeInitialURLString()
        let url: String
        if !creationURL.isEmpty {
            url = creationURL
        } else if let deferred = tab.loadAfterAttach {
            tab.loadAfterAttach = nil
            url = deferred.absoluteString
        } else {
            url = ""
        }
        blank.handBrowserOver()
        // Activated as `joinSparePage` does: a never-shown placeholder may still count hidden in Chromium.
        hostView.inTree.movingPage { _ = shim.tabActivate(browser) }
        lastActivated = browser
        // Defer synchronous `CEFTab.load` calls while `thawDevToolsFreeze` is in flight so a load
        // never runs inside the still-frozen placeholder browser (including empty-URL `PageWebView.attachChromium`).
        tab.placeholderThaw = (true, nil)
        runtime.register(tab, browser: browser)
        runtime.pageSpareWindow?.placeholdersAdopted += 1
        // No browser left, so this only leaves the host (`CEFTab.close`).
        blank.close()
        // A load the user or an agent started meanwhile (`CEFTab.load`) is the page's own: the address never replaces it.
        let navigation = tab.navigation
        let budget = adoptedCommitBudget
        // Frozen through DevTools as soon as it existed (`CEFTab.freezeNeverShownPage`). The address loads only
        // after Chromium answered the thaw: a load sent beside it ran in the still-frozen page and the New Tab
        // page stayed blank on the second Command-T (CMUX-1004). One DevTools round trip, still no `tab_add`.
        // The freeze also hid the page to Chromium, and the activation above changes nothing for the window's
        // active tab, so after the load the page reads its visibility again (`thawDevToolsFreeze`): a page shown
        // in child-window mode drew nothing (`document.visibilityState` "hidden", no animation frames) until a tab
        // switch, an app hide or a resize (Debug Settings, 2026-12-02).
        runtime.thawDevToolsFreeze(browser) { [weak self, weak tab] _ in
            guard let tab else { return }
            let deferredURL = tab.placeholderThaw.url
            tab.placeholderThaw = (false, nil)
            // Still this tab's live browser: a thaw that failed because the browser closed meanwhile loads nothing.
            guard let self, self.runtime.tabsByBrowser[browser] === tab, tab.browserID == browser, !tab.isClosed else { return }
            let targetURL: String
            if let deferredURL, !deferredURL.isEmpty {
                targetURL = deferredURL
            } else if !url.isEmpty, tab.navigation == navigation {
                targetURL = url
            } else {
                return
            }
            self.runtime.devToolsOrder.post(browser) { [weak self, weak tab] in
                guard let self, let tab, self.runtime.tabsByBrowser[browser] === tab, tab.browserID == browser, !tab.isClosed else { return false }
                self.runtime.shim?.loadURL(browser, targetURL)
                return true
            }
            // A user navigation deferred while the placeholder was frozen is already the user's
            // own load. Do not let the generic safety net replay it after thaw.
            if let deferredURL, !deferredURL.isEmpty { return }
            // The safety net: a first navigation that never committed loads once more, so the worst case is a slow
            // open, never an empty tab. Once only, never after a commit, never over another address the tab was
            // sent to meanwhile: no second load of a page that opened. A one-shot deadline the tab holds, which its
            // commit cancels (`CEFTab.adoptedCommitCheck`), so a page that opened wakes nothing.
            let check = DemandTimer(owner: "CEFPaneHost.adoptedCommit")
            tab.adoptedCommitCheck = check
            check.schedule(after: budget, reason: "adopted page commit check") { @MainActor [weak self, weak tab] in
                guard let self, let tab, tab.adoptedCommitCheck === check else { return }
                tab.adoptedCommitCheck = nil
                guard self.runtime.tabsByBrowser[browser] === tab, tab.browserID == browser, !tab.isClosed, tab.committedURL == nil,
                      Self.isSameAddress(tab.state.url, targetURL) else { return }
                CEFPageFreeze.devTools.thaw(browser, runtime: self.runtime)
                self.runtime.shim?.loadURL(browser, targetURL)
            }
        }
        // Never inside Chromium's creation stack (this may run inside OnAfterCreated, `windowCreated`).
        endOfTurn { [weak self] in self?.adoptParkedTabs() }
        return browser
    }

    /// The tab's address is still the one its adopted page loads (nil: no address yet, as before its first load
    /// started). A trailing slash Chromium adds to the visible address is the same address.
    static func isSameAddress(_ address: URL?, _ url: String) -> Bool {
        guard let address else { return true }
        func trimmed(_ text: String) -> String { text.hasSuffix("/") ? String(text.dropLast()) : text }
        return trimmed(address.absoluteString) == trimmed(url)
    }

    /// `tab` takes the spare page when one is ready and the tab may (`CEFSpareWindow.takePage`):
    /// the page moves into this window unless it is in it already (a pane that took the spare
    /// window), becomes Chromium's active tab when `activates` (as `tab_add` with activate does), is
    /// registered as `tab`'s browser, and loads the tab's address as its first navigation (the page
    /// was made with an empty URL, so it has no history entry before it). Nil: no spare page, or it
    /// could not move (it closes; the caller makes the tab's browser with `tab_add`).
    func joinSparePage(_ tab: CEFTab, anchor: Int32, activates: Bool) -> Int32? {
        guard let shim = runtime.shim, let page = runtime.spareWindow.takePage(for: tab, in: self) else { return nil }
        // A move can expose the spare browser immediately. Configure its first
        // frame for this pane before changing windows, so the old spare frame
        // can never appear as a white or stale opaque placeholder.
        tab.applyPageBackground(to: page.browser)
        if page.host !== self {
            let move = { shim.tabMoveToWindow(page.browser, anchor, -1) }
            #if DEBUG || CMUX_BENCH_HOOKS
            let moved = runtime.benchMarks.span("cef.tab_move", move)
            #else
            let moved = move()
            #endif
            guard moved == 1 else {
                runtime.logger.error("CEF spare page \(page.browser) could not move into its pane's window; closing it")
                shim.close(page.browser)
                return nil
            }
        }
        // An agent-driven tab's address loads in `attach`, after its guard is set (`takeInitialURLString`).
        let url = tab.takeInitialURLString()
        if activates {
            // Chromium's echo of this activation is this host's own (`isForeignActivation`).
            lastActivated = page.browser
            hostView.inTree.movingPage { _ = shim.tabActivate(page.browser) }
        }
        runtime.register(tab, browser: page.browser)
        runtime.spareWindow.pageJoined(runtime: runtime)
        if page.ahead != nil { tab.replayEarlyEvents() }; if !url.isEmpty, url != page.ahead { shim.loadURL(page.browser, url) } // not again when the page began it before the tab took it (`CEFSpareWindow.loadAhead`): the tab replays that load's events
        return page.browser
    }
}
