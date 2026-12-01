import AppKit
import Foundation

/// Sized popups (`window.open` with window features, OAuth sign-in,
/// `chrome.windows.create({type: 'popup'})`) are shown in a floating panel
/// by the host app. A Chromium window shows one tab, so the popup cannot
/// stay a tab of its opener's window (the opener's pane would show the
/// popup, or go blank): it gets a popup host of its own, whose window is
/// created with an about:blank placeholder when the panel first shows the
/// popup; the popup then moves into it (`cmux_tab_move_to_window` keeps the
/// WebContents, so `window.opener` and `postMessage` keep working) and the
/// placeholder closes.
extension CEFPaneHost {
    static let popupPrefix = "popup-"

    var isPopupHost: Bool { key.pane.rawValue.hasPrefix(Self.popupPrefix) }

    /// Chromium inserted popup `browser` into this window as its foreground
    /// tab. It becomes a page of its own popup host (same profile and
    /// store), announced by the opener as `.openPopup`. `insideChromium`:
    /// called from Chromium's tab insertion (see `showOpenerBeforeCommit`).
    func adoptPopup(browser: Int32, bounds: CGRect?, opener: CEFTab?, insideChromium: Bool = true) {
        let id = BrowserTabID.random()
        let popupKey = CEFPaneKey(pane: BrowserPaneID(rawValue: Self.popupPrefix + id.rawValue),
                                  profile: key.profile, machineKey: key.machineKey, offTheRecord: key.offTheRecord)
        let host = runtime.host(for: popupKey, lifecycleTrace: lifecycleTrace, contextMenus: contextMenus)
        let tab = CEFTab(id: id, profile: key.profile, host: host, runtime: runtime)
        tab.machineStore = opener?.machineStore
        tab.navigationGuard = opener?.navigationGuard ?? .none
        tab.awaitsWindowMove = true
        tab.popupOpenerHost = self
        host.add(tab)
        runtime.register(tab, browser: browser)
        // The fork copied the opener's WebAuthn refusal (InheritWebAuthnMode): the person's input takes it back.
        tab.webAuthnRefused = opener?.webAuthnRefused ?? false
        tab.historyActorMarked = opener?.historyActorMarked ?? false // the fork copies it too (API 37)
        // Opened by a page: past a new tab's first paint (PageBackground), and
        // Chromium, not us, drives its document, so its page area is its own.
        tab.reachedFirstRealPage(settled: true)
        tab.replayEarlyEvents()
        tab.inheritDelegates(from: opener)
        showOpenerBeforeCommit(insideChromium: insideChromium)
        opener?.emit(.openPopup(tab, BrowserPopupRequest(features: bounds)))
    }

    /// Chromium made the popup this window's active tab: the opener's page
    /// went hidden and the popup's blank view took the opener's place in this
    /// pane (in tree, the fork moves the active tab's view into the pane). The
    /// opener is the active tab again before Core Animation commits this
    /// run-loop turn, so no frame shows the popup's blank page in the opener's
    /// pane. Inside Chromium's tab insertion, which forbids tab strip
    /// changes, that waits for `endOfTurn`: a run-loop block, which runs after
    /// Chromium's stack returned and before the turn's commit. A main-actor
    /// Task ran after a commit: the opener's pane went white for one to three
    /// frames on every popup (fleet recording, 2026-11-30). Already outside
    /// Chromium (an adoption `placeUnplaced` deferred) it runs at once: a
    /// block scheduled from inside a block can miss the commit.
    private func showOpenerBeforeCommit(insideChromium: Bool) {
        guard insideChromium else { return reactivateVisibleTab() }
        endOfTurn { [weak self] in self?.reactivateVisibleTab() }
    }

    /// Makes the tab this host shows Chromium's active tab again.
    func reactivateVisibleTab() {
        guard let visible = visibleTab, !visible.awaitsWindowMove, let browser = visible.browserID else { return }
        lastActivated = browser
        _ = runtime.shim?.tabActivate(browser)
    }

    /// The panel shows a popup that is still in its opener's window: create
    /// this host's window with a placeholder (`windowCreated` then moves the
    /// popup in). A live window takes it at once.
    func ensureOwnWindow(for tab: CEFTab) {
        switch window {
        case .live:
            Task { @MainActor [weak self] in self?.movePopupsIn() }
        case .creating:
            break
        case .none:
            let blank = CEFTab(id: .random(), profile: key.profile, host: self, runtime: runtime)
            blank.machineStore = tab.machineStore
            blank.navigationGuard = tab.navigationGuard
            placeholder = blank
            add(blank)
            ensureCreated(blank)
        }
    }

    /// Moves every popup waiting in its opener's window into this host's
    /// live window, shows the visible one, closes the placeholder, and lets
    /// the openers show their own pages again. A popup that cannot move
    /// (fork without `cmux_tab_move_to_window`) closes rather than take over
    /// its opener's pane.
    func movePopupsIn() {
        guard case .live = window, runtime.shim != nil, anchorBrowser != nil else { return }
        keepingKey { moveWaitingTabsIn() }
    }

    private func moveWaitingTabsIn() {
        guard let shim = runtime.shim, let anchor = anchorBrowser else { return }
        var openers: [CEFPaneHost] = []
        for tab in tabs where tab.awaitsWindowMove { // a copy: a tab that goes home leaves `tabs`
            guard let browser = tab.browserID else { continue }
            #if DEBUG || CMUX_BENCH_HOOKS
            let moved = runtime.benchMarks.span("cef.tab_move") { shim.tabMoveToWindow(browser, anchor, -1) }
            #else
            let moved = shim.tabMoveToWindow(browser, anchor, -1)
            #endif
            if moved == 1 {
                tab.awaitsWindowMove = false
                tab.regroupedFrom = nil
                if let opener = tab.popupOpenerHost { openers.append(opener) }
            } else if tab.homeHost != nil {
                // An agent's background tab stays its pane's, open: it is drawn as before.
                runtime.logger.error("CEF tab \(browser) could not move into an agent window; it stays in its pane")
                tab.agentWindowRefused = true
                returnHome(tab)
            } else if let from = tab.regroupedFrom {
                // A tab joining its pane's window stays open in the window it had.
                runtime.logger.error("CEF tab \(browser) could not move into its pane's window; it stays in its own")
                returnFromRegroup(tab, to: from)
            } else {
                runtime.logger.error("CEF popup \(browser) could not move into its own window; closing it")
                tab.close()
            }
        }
        if let visible = visibleTab, !visible.awaitsWindowMove, let browser = visible.browserID {
            lastActivated = browser
            _ = shim.tabActivate(browser)
            // The shown popup names the page window now: its placeholder closes below.
            hostView.layerHosting.pageShown(browser: browser)
            hostView.inTree.pageShown(browser: browser)
            hostView.postGeometryChange()
        }
        if let blank = placeholder, tabs.contains(where: { $0 !== blank && !$0.awaitsWindowMove && $0.browserID != nil }) {
            placeholder = nil
            blank.close()
        }
        for opener in openers { opener.reactivateVisibleTab() }
    }
}
