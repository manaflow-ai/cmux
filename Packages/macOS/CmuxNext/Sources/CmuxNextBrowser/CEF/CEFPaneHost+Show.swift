import Foundation
import os

extension CEFPaneHost {
    /// Makes the shown tab's browser Chromium's active tab and puts the page window over this
    /// host's view. Also for a tab whose browser joined a live window after the frame
    /// (`createDeferred`) or once its window came up (`windowCreated`): `tab_add` alone left
    /// that pane on its empty themed area, or the page at the place and clip the fork last read.
    /// `activate`: false when Chromium already made it the active tab (`tab_add` with activate,
    /// the window's first tab), so one activation, and one echo of it, reaches Chromium.
    func showBrowser(of tab: CEFTab, activate: Bool = true) {
        guard let browser = tab.browserID else { return }
        if activate {
            lastActivated = browser
            tabSwitchMark("activate")
            hostView.inTree.movingPage { _ = runtime.shim?.tabActivate(browser) }
            tabSwitchMark("activated")
        }
        hostView.layerHosting.pageShown(browser: browser)
        hostView.inTree.pageShown(browser: browser)
        hostView.postGeometryChange()
        if activate { runtime.pump?.scheduleRunIfDue() }
        // A window-wide side panel stays open across tabs: no event.
        tab.sidePanel.scheduleRefresh()
    }

    /// `tab` shows in this turn with its input window out of the window: that window comes in after this turn's frame
    /// (`CEFLayerHosting.pageAppeared`). Asked when the tab's view appears (`present`) and when the content lifecycle
    /// reveals it (`CEFTab.setContentVisible`): a switch between two page tabs of a pane binds the incoming page's view
    /// before it reveals the tab, so `present` still saw the host hidden, the page took no hold, and the fork ordered
    /// its window in before the switch's commit (TAB SWITCH TAIL: 18 of 40 switches a refresh or more late, macOS 26.7).
    /// A host whose page window was out when the show began has no window in the window, whatever sits at its rect:
    /// in that switch the leaving page's window still fills the same page area.
    func holdFirstFrameIfAppeared(_ tab: CEFTab) { // perf-hot: 10ms tab-switch (every Chromium tab show)
        guard visibleTab === tab, tab.appearedThisTurn, !hostView.isHidden, tab.browserID != nil, !tab.awaitsWindowMove else { return }
        // A page whose window has the keys from its grant is in the window, whatever the host's place says now. Cmd-N's
        // page, shown again when its workspace is put in the window, was detached with the keys: AppKit gave them to the
        // cmux window with no responder and the keys typed until the hold's grant were lost ("i did cmd n and started
        // typing and it didnt have focus", cmdn-typing bench, cmux21: 7 of 30 runs).
        let windowInWindow = tab.pageWindowHasTheKeys || (shownWithWindowOut !== tab && (tab.pageWindow != nil || (sameTurnSwitch === tab && hostView.layerHosting.page != nil && !hostView.layerHosting.isDetached)))
        // The hold's end grants the kept ask of the tab this host shows then (a tab switch in the hold).
        hostView.layerHosting.pageAppeared(windowInWindow: windowInWindow) { [weak self] in self?.visibleTab?.grantPendingFocusIfShown() }
    }

    /// Finishes `windowCreated` after `OnAfterCreated` returns and CEF attaches `Browser*` (`SetBrowser`).
    func finishWindowCreated(windowTab: CEFTab?, browser: Int32) {
        if case .live(let current) = window, current == 0, let id = runtime.shim?.tabWindowID(browser), id != 0 {
            window = .live(window: id); runtime.orphans.windowBecameLive(self)
        }
        guard isLive else { return }
        for waiting in tabs where waiting !== windowTab && waiting.browserID == nil && waiting.isCreationPending && !waiting.isClosed {
            waiting.isCreationPending = false; _ = addToWindow(waiting, takesSparePage: false)
        }
        if let visible = visibleTab, !visible.awaitsWindowMove, let id = visible.browserID {
            if id != lastActivated { lastActivated = id; hostView.inTree.movingPage { _ = runtime.shim?.tabActivate(id) } }
            showBrowser(of: visible, activate: false)
        }
    }

    /// The pane's layout spring landed (`CEFTabContentView.paneMotionDidSettle`): the fork re-reads
    /// the shown page's place and clip at the landed frame. A spring that holds the page at its rest
    /// size moves and clips only its ancestors, which the fork hears only while it tracks the view's
    /// current superview chain; the landing must never leave the page at a mid-motion place or clip.
    func paneMotionSettled(_ tab: CEFTab) {
        guard visibleTab === tab, tab.browserID != nil, !tab.awaitsWindowMove else { return }
        hostView.postGeometryChange()
    }
}

/// Tab switch timeline marks (cx-asb1): wall-clock ms, so a bench can line
/// them up with the page's own clock. Debug level: nothing is written unless
/// a `log stream --level debug` reads category "tab-switch".
private let tabSwitchLog = Logger(subsystem: "com.cmuxterm.app.next", category: "tab-switch")
private func tabSwitchMark(_ name: String) {
    tabSwitchLog.debug("tab-switch \(name, privacy: .public) \(Date().timeIntervalSince1970 * 1_000, format: .fixed(precision: 3), privacy: .public)")
}
