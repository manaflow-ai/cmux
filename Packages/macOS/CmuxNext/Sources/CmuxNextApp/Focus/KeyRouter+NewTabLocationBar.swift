import AppKit
import CmuxNextAgentPane
import CmuxNextFocus

extension NewTabInputCoordinator {
    /// Focus Location Bar (Cmd-L) targeted a native omnibar over the New Tab page: end any armed
    /// Cmd-T hold immediately so a late `newTab.inputReady` (from `nt-boot.js` or lazy React)
    /// cannot drain focus back into the web page.
    func releaseForLocationBar(in window: NSWindow?) {
        guard let window, let entry = entry(for: window) else { return }
        release(entry, why: "focus location bar")
    }

    /// `window`'s focus settled: if focus moved to a native text field / chrome / overlay after the
    /// New Tab page showed (e.g. clicking or Cmd-L into `NewTabOmnibarRow`), suppress HTML composer
    /// auto-focus and end any armed key hold so it cannot steal focus back. When focus returns to a
    /// New Tab page's content, clear Swift's suppression flag so reloads stay in sync with JS.
    func focusDidSettle(_ focus: FocusState, in window: NSWindow?) {
        guard let window else { return }
        if case .agentPage(let paneKey, _) = focus.resolved,
           let controller = router?.focus(for: window).0,
           case .agent(let page)? = controller.content?.paneController(key: paneKey)?.currentContent,
           page.model.newTab != nil, page.model.suppressesNewTabAutoFocus {
            page.model.suppressesNewTabAutoFocus = false
        }
        if Self.isNonContentFocus(focus.resolved) {
            let omnibarFocused = suppressNewTabAutoFocusIfOmnibarFocused(in: window)
            if let entry = entry(for: window),
               omnibarFocused || (entry.shown && focus.generation != entry.openedFocusGeneration) {
                release(entry, why: "focus moved to \(focus.resolved)")
                return
            }
        }
        flush(in: window)
    }

    static func isNonContentFocus(_ resolved: FocusState.Resolved) -> Bool {
        switch resolved {
        case .textField, .addressBar, .findBar, .sidebar, .sidebarField, .overlay: true
        default: false
        }
    }

    static func responderIsInNewTabLocationBar(_ window: NSWindow, page view: AgentPaneView,
                                               pane: PaneController? = nil) -> Bool {
        guard let responder = window.firstResponder as? NSView else { return false }
        if let bar = view.topBar.view, responder.isDescendant(of: bar) { return true }
        if let ownRow = pane?.view.rowField.shownOwnRow, responder.isDescendant(of: ownRow) { return true }
        return false
    }

    /// True when `window.firstResponder` sits inside the location bar of any shown New Tab pane.
    static func responderIsInAnyNewTabLocationBar(_ window: NSWindow, controller: WindowController) -> Bool {
        paneWithFocusedNewTabLocationBar(in: window, controller: controller) != nil
    }

    static func allowsPageDrain(_ view: AgentPaneView, pane: PaneController, in window: NSWindow,
                                openedGeneration: UInt64) -> Bool {
        guard !view.model.suppressesNewTabAutoFocus,
              !responderIsInNewTabLocationBar(window, page: view, pane: pane) else { return false }
        if let controller = pane.services.windowController(showing: pane) {
            let state = controller.focus.currentState()
            if isNonContentFocus(state.resolved), state.generation != openedGeneration { return false }
        }
        return true
    }

    static func allowsIncomingDrain(_ view: AgentPaneView, in window: NSWindow, router: KeyRouter?) -> Bool {
        guard !view.model.suppressesNewTabAutoFocus else { return false }
        let hostPane = hostingPane(of: view, in: router?.focus(for: window).0)
        return !responderIsInNewTabLocationBar(window, page: view, pane: hostPane)
    }

    /// Hosting pane for `view` in `controller`, if any.
    static func hostingPane(of view: AgentPaneView, in controller: WindowController?) -> PaneController? {
        controller?.content?.panes.values.first {
            if case .agent(let page)? = $0.currentContent { page === view } else { false }
        }
    }

    /// Whether `focus` moved to a non-content control *after* this hold opened (so a Cmd-N / Split /
    /// cold Cmd-T started from a browser address bar or sidebar still holds immediate typing).
    static func focusMovedToNonContentAfterOpening(_ state: FocusState, in window: NSWindow,
                                                   controller: WindowController,
                                                   openedGeneration: UInt64, shown: Bool) -> Bool {
        if responderIsInAnyNewTabLocationBar(window, controller: controller) { return true }
        return shown && isNonContentFocus(state.resolved) && state.generation != openedGeneration
    }

    @discardableResult
    private func suppressNewTabAutoFocusIfOmnibarFocused(in window: NSWindow) -> Bool {
        guard let controller = router?.focus(for: window).0,
              let (_, page) = Self.paneWithFocusedNewTabLocationBar(in: window, controller: controller) else { return false }
        page.suppressNewTabAutoFocus()
        return true
    }

    private static func paneWithFocusedNewTabLocationBar(in window: NSWindow,
                                                         controller: WindowController) -> (PaneController, AgentPaneView)? {
        guard let panes = controller.content?.panes.values else { return nil }
        for pane in panes {
            guard case .agent(let page)? = pane.currentContent, page.model.newTab != nil,
                  responderIsInNewTabLocationBar(window, page: page, pane: pane) else { continue }
            return (pane, page)
        }
        return nil
    }
}
