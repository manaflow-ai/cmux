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
    /// store), announced by the opener as `.openPopup`.
    func adoptPopup(browser: Int32, bounds: CGRect?, opener: CEFTab?) {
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
        // Chromium may have painted the popup before adoption. Keep the pane
        // ground until its document background read answers.
        tab.reachedFirstRealPage()
        tab.settleAdoptedPageBackground()
        tab.replayEarlyEvents()
        tab.inheritDelegates(from: opener)
        // Chromium made the popup this window's active tab. Show the opener
        // again on the next turn (this may run inside Chromium's tab
        // insertion, which forbids tab strip changes).
        Task { @MainActor [weak self] in self?.reactivateVisibleTab() }
        opener?.emit(.openPopup(tab, BrowserPopupRequest(features: bounds)))
    }

    /// Makes the tab this host shows Chromium's active tab again.
    func reactivateVisibleTab() {
        guard let visible = visibleTab, !visible.awaitsWindowMove, let browser = visible.browserID else { return }
        lastActivated = browser
        hostView.inTree.movingPage { _ = runtime.shim?.tabActivate(browser) }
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
            // Moving a painted WebContents can expose its old frame before the
            // destination host gets a chance to apply its own backdrop.
            tab.applyPageBackground(to: browser)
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
            hostView.inTree.movingPage { _ = shim.tabActivate(browser) }
            // The shown popup names the page window now: its placeholder closes below.
            hostView.layerHosting.pageShown(browser: browser)
            hostView.inTree.pageShown(browser: browser)
            hostView.postGeometryChange()
            // The popup window asked for its page's keyboard when it showed (`BrowserPopupWindows.open`), while the
            // page was still in its opener's window: the ask was kept (`awaitsWindowMove`), and the in-tree attach of
            // this window's placeholder came before the move, so nothing granted it. In tree the page takes the keys
            // only through a grant (no page window becomes key), so the move grants it now (CMUX-1255).
            visible.grantPendingFocusIfShown()
        }
        if let blank = placeholder, tabs.contains(where: { $0 !== blank && !$0.awaitsWindowMove && $0.browserID != nil }) {
            placeholder = nil
            blank.close()
        }
        for opener in openers { opener.reactivateVisibleTab() }
    }
}
