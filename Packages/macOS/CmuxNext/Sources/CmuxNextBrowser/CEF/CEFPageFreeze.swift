import Foundation

/// How the waiting spare page (`CEFSpareWindow.page`) was frozen, so its take thaws it the same way.
/// A page no one sees must cost no frames, timers or idle CPU: unfrozen, the spare window's
/// placeholder ran rAF at ~98/s at idle (fleet probe 4e065838, macOS 27). The renderer-path freeze
/// (`cmux_shim_tab_set_frozen`, fork API 29) opens no DevTools session, so the page keeps a shareable
/// renderer, but it refuses a page Chromium counts visible; then, and on older forks, DevTools
/// `Page.setWebLifecycleState`, as `CEFTab.freezeNeverShownPage` freezes the placeholder.
enum CEFPageFreeze: Equatable {
    case renderer, devTools

    static func freeze(_ browser: Int32, runtime: CEFRuntime) -> CEFPageFreeze {
        if runtime.forkFeatures.rendererPaths, let setFrozen = runtime.shim?.tabSetFrozen, setFrozen(browser, 1) == 1 { return .renderer }
        runtime.postDevToolsFreeze(browser)
        return .devTools
    }

    /// Thaws the page in the take's turn, before it moves and shows (`CEFPaneHost.joinSparePage`). The
    /// DevTools thaw keeps the page's call order (`CEFDevToolsCallOrder`): it never passes the freeze. It also
    /// gives the page its visibility back (`CEFRuntime.thawDevToolsFreeze`).
    func thaw(_ browser: Int32, runtime: CEFRuntime) {
        switch self {
        case .renderer: _ = runtime.shim?.tabSetFrozen?(browser, 0)
        case .devTools: runtime.thawDevToolsFreeze(browser)
        }
    }
}

/// The visibility reads after DevTools thaws (`CEFRuntime.thawDevToolsFreeze`), for `debug.cef`: a live check
/// sees that a thawed page's views were found and read.
struct CEFThawVisibilityReads: Equatable {
    /// Thaws whose page read its visibility again.
    var reads = 0
    /// Page views that read it, over all of them (0 per read: no page view found, or a shim without the call).
    var views = 0
}

extension CEFRuntime {
    /// Freezes `browser` through DevTools `Page.setWebLifecycleState` in its DevTools call order, counted in
    /// ``devToolsFreezes``: a thaw sent before it reads no visibility once answered.
    ///
    /// - Returns: As ``postDevTools(_:method:params:)``: false when Chromium refused it now (the page is gone).
    @discardableResult
    func postDevToolsFreeze(_ browser: Int32) -> Bool {
        devToolsFreezes[browser, default: 0] += 1
        return postDevTools(browser, method: "Page.setWebLifecycleState", params: ["state": "frozen"])
    }

    /// Thaws `browser`, a page frozen through DevTools `Page.setWebLifecycleState`, in its DevTools call order, and
    /// gives it its visibility back once Chromium answered (after `answered` ran).
    ///
    /// Chromium's DevTools freeze hides the page first (`WebContents::WasHidden`, then `SetPageFrozen(true)`;
    /// content/browser/devtools/protocol/page_handler.cc), and its thaw only unfreezes it (`SetPageFrozen(false)`).
    /// Chromium reads a page's visibility again only when its view moves into a window, hides or shows, or its
    /// window's occlusion changes. A page shown with no such change (the cmux pages' spare placeholder: it is already
    /// its window's active tab, and its window was never shown) stayed hidden after its thaw:
    /// `document.visibilityState` "hidden", no animation frames, a blank page area until a tab switch, an app hide or
    /// a resize. So once the thaw is answered (the freeze before it has run too: one call order), the page's own view
    /// reads its visibility as Chromium reads it at those moments (``readPageVisibility(_:freezesAtThaw:)``): a shown
    /// page is visible again, and a hidden pane's page stays hidden (its view is hidden). Only a page its page window
    /// shows reads: the shim reaches no other page's view out of tree, and a background tab needs no read, since its
    /// activation moves its view into the window and Chromium reads it then. A page whose page window was never shown
    /// has no hidden view (the fork hides a widget only once it was visible), so it reads visible again, as it was
    /// before its freeze: the same as a page made ahead that built its own window, never shown. A thaw that ended
    /// because the browser closed or quit began reads nothing, and neither does one a freeze followed.
    ///
    /// - Parameter answered: Runs once the thaw ended, before the visibility read: true when Chromium answered it with
    ///   success; false when it answered with an error, gave no answer in time, or the browser closed. What must wait
    ///   for the thaw (an adopted page's first load, CMUX-1004) runs here, so the read never delays it.
    /// - Returns: False when Chromium refused the thaw in the caller's turn (the page is gone); true when it went, or
    ///   waits its turn in the page's DevTools call order.
    @discardableResult
    func thawDevToolsFreeze(_ browser: Int32, answered: (@MainActor @Sendable (Bool) -> Void)? = nil) -> Bool {
        let freezes = devToolsFreezes[browser, default: 0]
        var went = true
        let thaw = startDevTools(browser, method: "Page.setWebLifecycleState", params: ["state": "active"],
                                 sentNow: { went = $0 }) { true }
        // task-owner: one page's thaw; ends with Chromium's answer, the browser's close or the DevTools timeout, then
        // the caller's step and at most one visibility read.
        // main-hop-allow: it waits on Chromium's DevTools answer, not a frame; then one shim call.
        Task { @MainActor [weak self] in
            do {
                _ = try await thaw()
                answered?(true)
            } catch BrowserTabError.closed {
                answered?(false)
                return
            } catch {
                // Chromium answered with an error, or gave no answer within the DevTools timeout, which starts only
                // once the thaw was sent. Its browser process runs `Page.setWebLifecycleState` inside the shim's send
                // (`PageHandler`), so a thaw that was sent has run by now: the page still reads its visibility, which
                // changes nothing for a page the error left as it was.
                answered?(false)
            }
            self?.readPageVisibility(browser, freezesAtThaw: freezes)
        }
        return went
    }

    /// `browser`'s page view reads its visibility again (`cmux_shim_tab_update_visibility`), counted in
    /// ``thawVisibilityReads``, only when that view is this page's own and no freeze went since the thaw:
    /// - the page is its host's active Chromium tab, or its host's page in tree. Out of tree the shim reaches the page
    ///   view its page window shows, the active tab's: for a background tab that is another page, frozen perhaps, and
    ///   a read in a never-shown window would show and unfreeze it (`SetFrameTreeVisibility`) while the hidden-page
    ///   planners count it frozen;
    /// - ``devToolsFreezes`` is still `freezesAtThaw`: a freeze sent after the thaw hid the page again, and the read
    ///   would show it.
    /// Nothing with a shim built before the call.
    func readPageVisibility(_ browser: Int32, freezesAtThaw: Int) {
        guard devToolsFreezes[browser, default: 0] == freezesAtThaw, let tab = tabsByBrowser[browser],
              tab.browserID == browser, !tab.awaitsWindowMove,
              tab.host.lastActivated == browser || tab.host.hostView.inTree.isInTree && tab.host.hostView.inTree.browser == browser,
              let read = shim?.tabUpdateVisibility else { return }
        let views = read(browser)
        guard views >= 0 else { return }
        thawVisibilityReads.reads += 1
        thawVisibilityReads.views += Int(views)
    }
}
