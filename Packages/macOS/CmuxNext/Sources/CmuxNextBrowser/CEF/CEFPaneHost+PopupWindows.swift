import AppKit
import CmuxNextWakeups
import Foundation

/// When cmux turns on the fork's popup windows. Fork API 11 (release
/// cmux.10) has them, but there the attached window never shows and its
/// CMUX_POPUP_WINDOW_CREATED window id is not the id chrome.windows returns.
/// Fork API 13 (cmux.11) reads the id when it sends the event and shows the
/// window after it is a child window. Older forks keep the older behavior:
/// the window guard moves the popup's tab into the panel through a pane
/// window.
nonisolated enum CEFPopupWindows {
    static let minimumForkAPI = 13

    static func isEnabled(forkAPIVersion: Int) -> Bool { forkAPIVersion >= minimumForkAPI }

    /// How long a kept popup window may wait for its panel. A panel attaches in the turn it shows,
    /// or when its view first reaches a window; a window still hidden after this never will.
    static let attachLimit: Duration = .seconds(10)

    /// True when `bounds` (a CMUX_POPUP_WINDOW_BOUNDS report) is only the
    /// attached window following the panel's view (`hostFrame`, the view in
    /// screen DIPs from the primary display's top-left). Feeding that back
    /// would resize the panel by its title bar each time.
    static func isOwnPlacement(_ bounds: CGRect, hostFrame: CGRect?) -> Bool {
        guard let hostFrame else { return false }
        return abs(bounds.minX - hostFrame.minX) <= 1 && abs(bounds.minY - hostFrame.minY) <= 1
            && abs(bounds.width - hostFrame.width) <= 1 && abs(bounds.height - hostFrame.height) <= 1
    }
}

/// Extension popup windows (fork API 11). `chrome.windows.create({type:
/// "popup"})` makes a Chromium window of its own; the fork keeps it hidden
/// (it used to move its tab into a pane window and close it, so the window
/// id the extension got stopped working). cmux shows it in the floating
/// popup panel, like a sized `window.open` popup, but instead of moving the
/// tab into a new window, the popup host attaches the extension's own
/// window to its view (`cmux_popup_window_attach`). The window id then stays
/// valid until the panel closes; `chrome.windows.update` bounds resize the
/// panel (`.resizePopup`) and `chrome.windows.remove` closes the tab, which
/// closes the panel.
extension CEFPaneHost {
    /// A popup host for window `window` holding its tab `browser`, announced
    /// by `opener` (a pane's visible tab) as `.openPopup`.
    func adoptPopupWindow(window: Int32, browser: Int32, bounds: CGRect?, opener: CEFTab) {
        let id = BrowserTabID.random()
        let popupKey = CEFPaneKey(pane: BrowserPaneID(rawValue: Self.popupPrefix + id.rawValue),
                                  profile: key.profile, machineKey: key.machineKey, offTheRecord: key.offTheRecord)
        let host = runtime.host(for: popupKey, lifecycleTrace: lifecycleTrace, contextMenus: contextMenus)
        host.popupWindow = window
        // The extension's own Chromium window is attached over the popup host's view as a child window
        // (`cmux_popup_window_attach`): its page is never in the tree. Its presentation must say so, or every focus
        // grant waits for an in-tree attach that never comes and the popout never takes the keys.
        host.hostView.inTree.isAllowed = false
        let tab = CEFTab(id: id, profile: key.profile, host: host, runtime: runtime)
        tab.machineStore = opener.machineStore
        tab.navigationGuard = opener.navigationGuard
        tab.popupOpenerHost = self
        host.add(tab)
        runtime.register(tab, browser: browser)
        // The page may have loaded before this adoption (its address and
        // title events reached no tab): start from its current entry.
        if let shim = runtime.shim, let json = shim.takeString(shim.tabNavigationEntries(browser)),
           let entry = CEFNavigationEntries(json: json)?.current {
            tab.handle(.address(browser: browser, url: entry.url))
            if !entry.title.isEmpty { tab.handle(.title(browser: browser, title: entry.title)) }
        }
        // The popup may already have a document, but its load events were sent
        // before adoption. Read its background before exposing an opaque base.
        tab.reachedFirstRealPage()
        tab.settleAdoptedPageBackground()
        tab.inheritDelegates(from: opener)
        host.closeUnattachedPopupWindow(tab)
        opener.emit(.openPopup(tab, BrowserPopupRequest(features: bounds)))
    }

    /// A kept popup window that no panel attaches within ``CEFPopupWindows/attachLimit`` closes its tab,
    /// so its extension gets `chrome.windows.onRemoved` (Bitwarden's passkey popout then falls back to
    /// the browser's own passkey). Before, a window no handler showed stayed hidden for good and the
    /// extension waited for ever; Chrome shows each such window, and the person closes it.
    func closeUnattachedPopupWindow(_ tab: CEFTab) {
        let window = popupWindow ?? 0
        let deadline = DemandTimer(owner: "CEFPaneHost.popupAttach", clock: runtime.clock)
        popupAttachDeadline = deadline
        // A deadline, not a poll: an attach cancels it, a closed tab makes it do nothing.
        deadline.schedule(after: CEFPopupWindows.attachLimit) { @MainActor [weak self, weak tab] in
            guard let self, let tab, !tab.isClosed, self.window == .none else { return }
            self.runtime.logger.error("CEF popup window \(window) was not shown; closing it")
            self.runtime.notePopupWindow("window=\(window) closed: no panel attached it")
            tab.close()
        }
    }

    /// The panel shows the popup: the hidden window is attached over this
    /// host's view (never inside a Chromium event; this runs from the view
    /// lifecycle). Returns true when this call handled `tab`. A window that
    /// cannot attach closes its tab, so no hidden window stays behind.
    func attachPopupWindowIfNeeded(_ tab: CEFTab) -> Bool {
        guard let popupWindow, case .none = window, let shim = runtime.shim else { return false }
        guard let browser = tab.browserID, hostView.window != nil else {
            lifecycleTrace.record(tab.id, "popup-window-attach deferred browser=\(tab.browserID ?? 0) window=\(hostView.window != nil)")
            return true
        }
        let size = hostView.bounds.size
        lifecycleTrace.record(tab.id, "popup-window-attach window=\(popupWindow) size=\(Int(size.width))x\(Int(size.height))")
        runtime.notePopupWindow("window=\(popupWindow) attach")
        if shim.popupWindowAttach(popupWindow, Unmanaged.passUnretained(hostView).toOpaque(),
                                  max(size.width, 1).clampedInt32, max(size.height, 1).clampedInt32) == 1 {
            window = .live(window: popupWindow)
            popupAttachDeadline?.cancel()
            popupAttachDeadline = nil
            lastActivated = browser
            hostView.inTree.movingPage { _ = shim.tabActivate(browser) }
            hostView.postGeometryChange()
            lifecycleTrace.record(tab.id, "popup-window-attached")
            runtime.notePopupWindow("window=\(popupWindow) attached")
        } else {
            runtime.logger.error("CEF popup window \(popupWindow) did not attach; closing its tab")
            tab.close()
        }
        return true
    }
}

extension CEFRuntime {
    /// CMUX_POPUP_WINDOW_CREATED: runs on the next main-actor turn (the
    /// event arrives inside Chromium's window creation).
    func popupWindowCreated(window: Int32, browser: Int32) {
        Task { @MainActor [weak self] in
            self?.notePopupWindow("created window=\(window) browser=\(browser)")
            self?.adoptPopupWindow(window: window, browser: browser)
        }
    }

    /// The tab a popup window opens over: the last shown web pane's tab when
    /// that pane is in a window, else another web pane's in a window, else the
    /// last shown web pane's or any web pane's (the last shown pane may have
    /// lost its tab, as when an extension removed a tab it had moved there; a
    /// pane in no window defers the attach). A web pane has a regular profile's
    /// store: an extension's window (`chrome.windows.create`) belongs to one,
    /// and a cmux page (Home, an agent chat, New Tab; its store is off the
    /// record) lets no popup open, so the window closed at once. Nil when no
    /// web pane shows: the window closes and the extension sees it removed.
    func popupWindowOpener() -> CEFTab? {
        let panes = hosts.values.filter { $0.hostsExtensionWindows && $0.visibleTab != nil }
        let last = lastShownWebHost.flatMap { last in panes.first { $0 === last } }
        if let last, last.hostView.window != nil { return last.visibleTab }
        return (panes.first { $0.hostView.window != nil } ?? last ?? panes.first)?.visibleTab
    }

    private func adoptPopupWindow(window: Int32, browser: Int32) {
        guard browser != 0, tabsByBrowser[browser] == nil, !orphans.ledger.isClosed(browser) else {
            notePopupWindow("window=\(window) browser=\(browser) skipped: known=\(tabsByBrowser[browser] != nil) closed=\(orphans.ledger.isClosed(browser))")
            return
        }
        orphans.unplaced[browser] = nil
        let opener = popupWindowOpener()
        notePopupWindow("window=\(window) browser=\(browser) adopt opener=\(opener?.state.url?.absoluteString ?? "none") "
                        + "shown=\(opener?.host.hostView.window != nil) last=\(lastShownHost?.visibleTab != nil)")
        guard let opener else {
            // No cmux window to show it over: close it (chrome.windows sees
            // the window removed).
            logger.error("CEF popup window \(window) has no pane to open over; closing it")
            shim?.close(browser)
            return
        }
        opener.host.adoptPopupWindow(window: window, browser: browser, bounds: popupWindowBounds(window), opener: opener)
    }

    /// CMUX_POPUP_WINDOW_BOUNDS (chrome.windows.update): the panel follows.
    func popupWindowBoundsChanged(window: Int32) {
        guard let host = hosts.values.first(where: { $0.popupWindow == window }), let tab = host.visibleTab ?? host.tabs.first,
              let bounds = popupWindowBounds(window) else { return }
        guard !CEFPopupWindows.isOwnPlacement(bounds, hostFrame: host.hostView.screenFrameFromTop) else { return }
        tab.emit(.resizePopup(BrowserPopupRequest(features: bounds)))
    }

    /// Screen DIPs from the top-left of the primary display, as window
    /// features are.
    private func popupWindowBounds(_ window: Int32) -> CGRect? {
        guard let shim else { return nil }
        var x: Int32 = 0, y: Int32 = 0, width: Int32 = 0, height: Int32 = 0
        guard shim.popupWindowBounds(window, &x, &y, &width, &height) == 1 else { return nil }
        return CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(width), height: CGFloat(height))
    }
}

extension NSView {
    /// This view's frame in screen DIPs from the primary display's top-left
    /// (Chromium's screen coordinates), or nil outside a window.
    var screenFrameFromTop: CGRect? {
        guard let window, let primary = NSScreen.screens.first else { return nil }
        let frame = window.convertToScreen(convert(bounds, to: nil))
        return CGRect(x: frame.minX, y: primary.frame.maxY - frame.maxY, width: frame.width, height: frame.height)
    }
}

extension CEFRuntime {
    /// The latest popup window events (`debug.cef` `popup_windows`).
    func notePopupWindow(_ event: String) { windowRequests.log.notePopupWindow(event) }
}
