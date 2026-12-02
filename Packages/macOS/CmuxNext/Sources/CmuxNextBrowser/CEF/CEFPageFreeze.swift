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
        runtime.postDevTools(browser, method: "Page.setWebLifecycleState", params: ["state": "frozen"])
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
    /// Thaws `browser`, a page frozen through DevTools `Page.setWebLifecycleState`, in its DevTools call order, and
    /// gives it its visibility back once Chromium answered.
    ///
    /// Chromium's DevTools freeze hides the page first (`WebContents::WasHidden`, then `SetPageFrozen(true)`;
    /// content/browser/devtools/protocol/page_handler.cc), and its thaw only unfreezes it (`SetPageFrozen(false)`).
    /// Chromium reads a page's visibility again only when its view moves into a window, hides or shows, or its
    /// window's occlusion changes. A page shown with no such change (the cmux pages' spare placeholder: it is already
    /// its window's active tab, and its window was never shown) stayed hidden after its thaw:
    /// `document.visibilityState` "hidden", no animation frames, a blank page area until a tab switch, an app hide or
    /// a resize. So once the thaw is answered (the freeze before it has run too: one call order), the page view reads
    /// its visibility as Chromium reads it at those moments (`cmux_shim_tab_update_visibility`): a shown page is
    /// visible again, and a page that is really hidden (a background tab, out of its window; a hidden pane, its view
    /// hidden) stays hidden. A page whose page window was never shown has no hidden view (the fork hides a widget only
    /// once it was visible), so it reads visible again, as it was before its freeze (a media command's wake, a push to
    /// a hidden chat, a made-ahead page that took the placeholder in a hidden host); the hidden-page planners freeze
    /// it again. A thaw that ended because the browser closed or quit began reads nothing.
    ///
    /// - Returns: A wait that ends once the page read its visibility (or the browser was gone): true when Chromium
    ///   answered the thaw with success; false when it answered with an error, gave no answer in time, or the
    ///   browser closed.
    @discardableResult
    func thawDevToolsFreeze(_ browser: Int32) -> @MainActor @Sendable () async -> Bool {
        let thaw = startDevTools(browser, method: "Page.setWebLifecycleState", params: ["state": "active"]) { true }
        // task-owner: one page's thaw; ends with Chromium's answer, the browser's close or the DevTools timeout, then
        // one visibility read.
        // main-hop-allow: it waits on Chromium's DevTools answer, not a frame; then one shim call.
        let done = Task { @MainActor [weak self] () -> Bool in
            let answered: Bool
            do {
                _ = try await thaw()
                answered = true
            } catch BrowserTabError.closed {
                return false
            } catch {
                // Chromium answered with an error, or gave no answer within the DevTools timeout, which starts only
                // once the thaw was sent. Its browser process runs `Page.setWebLifecycleState` inside the shim's send
                // (`PageHandler`), so a thaw that was sent has run by now: the page still reads its visibility, which
                // changes nothing for a page the error left as it was.
                answered = false
            }
            self?.readPageVisibility(browser)
            return answered
        }
        return { await done.value }
    }

    /// `browser`'s page views read their visibility again (`cmux_shim_tab_update_visibility`), counted in
    /// ``thawVisibilityReads``. Nothing with a shim built before the call.
    func readPageVisibility(_ browser: Int32) {
        guard let read = shim?.tabUpdateVisibility else { return }
        let views = read(browser)
        guard views >= 0 else { return }
        thawVisibilityReads.reads += 1
        thawVisibilityReads.views += Int(views)
    }
}
