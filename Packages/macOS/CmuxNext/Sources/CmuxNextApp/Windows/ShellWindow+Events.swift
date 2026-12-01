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
        if WindowOverlayHost.takeEventFromBelow(event, in: self) { return } // a press or scroll on a toast is the toast's
        cursorRectHold?.windowWillSend(event, in: self)
        if presses.willSend(event, in: self) { return } // a divider press keeps the page's key; others' first click
        // A press in a workspace shown beside the focused one (`sidebar.multiView`) focuses it before it lands there.
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) { (windowController as? WindowController)?.focusOnScreenWorkspace(at: event.locationInWindow) }
        guard event.type == .leftMouseDown, !event.modifierFlags.contains(.control), // control-press: a right-click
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
