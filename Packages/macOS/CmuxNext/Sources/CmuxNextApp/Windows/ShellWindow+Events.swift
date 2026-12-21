import AppKit
import CmuxNextBridge
import CmuxNextDesign

extension ShellWindow {
    /// The window's one titlebar decision (`TitlebarDragPolicy`): a left
    /// mouse-down in the band is delivered as usual, then moves the window
    /// only when the policy says so; a double-click only runs the titlebar action (delivered, it zoomed twice: cosmic-gray 10-13).
    /// A pane's cursor-rect policy (`cursorRectHold`) sees every event first. An Option-press on a
    /// top-row tab bar's empty space drags its pane instead (`PaneSwapDrag`).
    override func sendEvent(_ event: NSEvent) {
        if (windowController as? WindowController)?.services.onboarding.immersiveController?.blocksMouseEvent(event, in: self) == true { return }; if WindowOverlayHost.takeEventFromBelow(event, in: self) { return } // a press or scroll on a toast is the toast's
        // Hit-test the modal before divider, workspace focus and titlebar drag policies.
        if (windowController as? WindowController)?.services.onboarding.setupModalController?.ownsInput(in: self) == true {
            return super.sendEvent(event)
        }
        cursorRectHold?.windowWillSend(event, in: self)
        if presses.willSend(event, in: self) { return } // a divider press keeps the page's key; others' first click
        // A press in a workspace shown beside the focused one (`sidebar.multiView`) focuses it before it lands there.
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) { (windowController as? WindowController)?.focusOnScreenWorkspace(at: event.locationInWindow) }
        guard event.type == .leftMouseDown, !event.modifierFlags.contains(.control), !isLockedByOnboarding, // control-press: a right-click
              TitlebarDragPolicy.decide(at: event.locationInWindow, in: self) == .movesWindow, !PaneSwapDrag.claims(event, in: self) else {
            return super.sendEvent(event)
        }
        if event.clickCount != 2 { super.sendEvent(event) }
        WindowTitlebar.handleMouseDown(event, in: self)
    }

    /// The pane policy may keep an invalidation for later (`CursorRectHoldPolicy`); every other
    /// invalidation is AppKit's as before.
    override func invalidateCursorRects(for view: NSView) {
        if cursorRectHold?.holdsInvalidation(for: view, in: self) == true { return }
        super.invalidateCursorRects(for: view)
    }

    /// A responder change reported inside an edit's teardown let the focus model put the responder
    /// back on a moving address bar, beginning an edit inside the one ending, until the watchdog
    /// stopped the app (cx-p0fz); the focus model hears of the teardown's changes once, at its end.
    override func endEditing(for object: Any?) { holdingResponderReports { super.endEditing(for: object) } }

    /// Runs `body` (an edit's end, a `makeFirstResponder`); its responder changes are reported once, at the outermost end.
    func holdingResponderReports<T>(_ body: () -> T) -> T {
        editTeardown.depth += 1
        let result = body()
        editTeardown.depth -= 1
        if editTeardown.depth == 0, editTeardown.pending { editTeardown.pending = false; BenchSpans.measure("focus.reportResponder") { reportResponder() } }
        return result
    }

    /// Tells the focus model the first responder changed, or holds that for the edit's end.
    func reportResponder() {
        guard editTeardown.depth == 0 else {
            editTeardown.pending = true
            return
        }
        guard let controller = windowController as? WindowController else { return }
        // A control of an overlay on the window itself (in-tree pages) holds the keys as the overlay panel did: the
        // focus model, which never heard of the panel's first responder, does not hear of this one either.
        if WindowOverlayHost.isInWindowOverlayView(firstResponder as? NSView, in: self) { return }
        controller.focus.responderDidChange(FocusResponderClassifier.classify(firstResponder, in: controller), source: .current)
    }

    override func becomeKey() {
        BenchSpans.mark("key.become") // debug.new_tab bench_create's key_changes
        cursorRectHold?.windowKeyStateWillChange(self)
        DebugTimings.markLaunch("window.present.become_key_start"); super.becomeKey(); DebugTimings.markLaunch("window.present.become_key_done") // startup-tti: show_start -> ordered_front split (marks the first only)
        focusLog?.keyChanged(self, becameKey: true, route: routeInFlight)
    }

    override func resignKey() {
        BenchSpans.mark("key.resign")
        focusLog?.keyChanged(self, becameKey: false, route: routeInFlight)
        cursorRectHold?.windowKeyStateWillChange(self)
        super.resignKey()
    }
}

/// The window's share of in-tree pages (`InTreePages`): the page focus rule of its one responder gate, and the keyboard
/// of an overlay that sits on the window itself instead of its panel.
extension ShellWindow {
    /// Whether the gate refuses making `responder`, a view of an in-tree Chromium page, the first responder: the page
    /// takes the keys only for the person's input aimed at it, a focus-model move to its pane, a routed move naming
    /// it (`routeTarget`), cmux's own grant (`InTreePageFocus.granting`), or a move inside the page that already has the
    /// keyboard (Chromium's focus restore to its new view). Chromium focusing a page that does not have the keyboard,
    /// `CefBrowserHost::SetFocus` outside a grant and a page's `window.focus()` are refused. False for every other
    /// responder and with the mode off.
    func refusesInTreePage(_ responder: NSResponder?, routeTarget: NSResponder?) -> Bool {
        guard InTreePages.shared.isActive, responder is NSView else { return false }
        let controller = windowController as? WindowController
        let event = (NSApp as? CmuxApplication)?.isHandlingSendEvent() == true ? controller?.services.inputDispatch.event : nil
        return InTreePages.shared.focus.refuses(responder, in: self, event: event, focusModelApplies: focus?.isApplying == true,
                                               focusedPane: { controller?.focus.currentState().pane },
                                               paneOf: { controller?.inTreePagePane(of: $0) }, routeTarget: routeTarget)
    }

    /// Tab in an in-window modal overlay moves inside it (its panel's key view loop did).
    override func selectNextKeyView(_ sender: Any?) {
        if WindowOverlayHost.cycleInWindowModal(of: self, forward: true) { return }
        super.selectNextKeyView(sender)
    }

    override func selectPreviousKeyView(_ sender: Any?) {
        if WindowOverlayHost.cycleInWindowModal(of: self, forward: false) { return }
        super.selectPreviousKeyView(sender)
    }
}

extension WindowController {
    /// The cmux pane an in-tree page container shows in: the pane whose view holds it, as `FocusResponderClassifier`
    /// classifies every responder (nil when it is in no pane). The browser cannot say: it knows its own tab key
    /// (`tab-…`), never the pane (`pane_…`), and a tab moves between panes.
    func inTreePagePane(of view: NSView) -> String? {
        guard let panes = content?.panes.values else { return nil }
        return panes.first { view.isDescendant(of: $0.view) }?.paneKey
    }
}
