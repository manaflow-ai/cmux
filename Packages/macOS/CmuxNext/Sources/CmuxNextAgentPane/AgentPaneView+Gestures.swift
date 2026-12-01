public import AppKit

/// The person's own key presses and clicks in this pane (``AgentPaneUserGestures``): the gesture
/// monitor (`init`) hands each event here before AppKit dispatches it.
extension AgentPaneView {
    /// The gesture monitor's handler, on the main thread before AppKit dispatches `event`: the
    /// decision reads event-time state, once, and is never made again later.
    func monitored(_ event: NSEvent) { judge(event, eventWindow: event.window) }

    /// A key press with the page focused, or a click on the page, by the person (``AgentPanePersonInput``):
    /// the user's gesture. `eventWindow` is the event's window (tests pass it: a synthesized event cannot resolve it).
    public func judge(_ event: NSEvent, eventWindow: NSWindow?) {
        // A Chromium page has its own window, a child of the pane's.
        if let window, let eventWindow, eventWindow !== window, eventWindow.parent === window {
            return judgeChromium(event, eventWindow: eventWindow)
        }
        guard let window, eventWindow === window else { return }
        switch event.type {
        case .keyDown:
            // A repeat (held or posted) ends the Set Up press: Send on a repeat never opens setup.
            if event.isARepeat { return model.gestures.repeatedKey() }
            guard (window.firstResponder as? NSView)?.isDescendant(of: webView) == true, showsForInput else { return }
        default:
            guard webView.bounds.contains(webView.convert(event.locationInWindow, from: nil)), showsForInput,
                  ownsClick(at: event.locationInWindow, in: window) else { return }
        }
        if !model.hostTouch.marked { model.hostTouch.mark(by: event) } // `showsForInput` above: a parked page has the pane's frame too, and gets no input
        // Repeats belong to the original press, whose DOM proof may still be redeeming.
        // A new page event revokes it, even when posted input cannot grant a fresh witness.
        model.gestures.pageInput()
        guard AgentPanePersonInput.isPerson(event, sources: eventSources) else { return recordPosted(event) }
        model.gestures.record(click: event.type != .keyDown, press: event.type != .keyDown || Self.isPressKey(event))
        if event.type == .keyDown { model.gestures.recordQuestionReturn(Self.isReturnKey(event)) }
        rememberLastFrameSoon() // what the person did shows in the frame a reload keeps (``AgentPaneDocumentCover``)
    }

    /// The same for an event in the Chromium page's own window (a child of the pane's window): a key
    /// while the page has the keyboard, or a click on the page.
    private func judgeChromium(_ event: NSEvent, eventWindow: NSWindow?) {
        guard page?.showsChromium == true, let eventWindow else { return }
        switch event.type {
        case .keyDown:
            // CEF can leave its child window non-key while a native file picker or attachment
            // handoff finishes. The event is still the person's physical key (checked below),
            // and the child is still this pane's page, so do not turn that brief focus transition
            // into a rejected send.
            if event.isARepeat { return model.gestures.repeatedKey() }
            guard chromiumPageContains(CGPoint(x: eventWindow.frame.midX, y: eventWindow.frame.midY), eventWindow: eventWindow) else { return }
        default:
            guard chromiumPageContains(eventWindow.convertPoint(toScreen: event.locationInWindow), eventWindow: eventWindow) else { return }
        }
        // The page window's own pane, not only a pane at its place: in a paint hold a new view lies at alpha 0 over the
        // one that still shows, with its Chromium page at the same rect, and must not take the outgoing page's input.
        guard showsForInput, let window, Self.chromiumAgentPane(under: eventWindow, in: window) === self else { return }
        if !model.hostTouch.marked { model.hostTouch.mark(by: event) }
        model.gestures.pageInput()
        guard AgentPanePersonInput.isPerson(event, sources: eventSources) else { return recordPosted(event) }
        model.gestures.record(click: event.type != .keyDown, press: event.type != .keyDown || Self.isPressKey(event))
        if event.type == .keyDown { model.gestures.recordQuestionReturn(Self.isReturnKey(event)) }
        rememberLastFrameSoon() // what the person did shows in the frame a reload keeps (``AgentPaneDocumentCover``)
    }

    /// Whether this pane shows, so input can be its own: not hidden (a parked tab's view stays in its pane, pane-sized)
    /// and not waiting drawn off screen (``AgentPageDrawnParking``).
    private var showsForInput: Bool { !isHiddenOrHasHiddenAncestor && AgentPageDrawnParking.holding(self) == nil }

    /// Whether a click at `point` (window coordinates) lands in this pane: the window's hit test, as AppKit
    /// dispatches it, ends in this view and in no other agent pane over it (a view parked under the tab shown).
    private func ownsClick(at point: CGPoint, in window: NSWindow) -> Bool {
        guard let content = window.contentView else { return false }
        var view = content.hitTest(content.superview?.convert(point, from: nil) ?? point)
        while let current = view, !(current is AgentPaneView) { view = current.superview }
        return view === self
    }

    /// A key press or click another process posted: a credit for Send, Retry and Approve only while
    /// Computer use can act as me is on (``AgentPaneUserGestures/recordPosted(driver:)``). The driver is
    /// named from the posting-process table, never by a system call here.
    private func recordPosted(_ event: NSEvent) {
        let gestures = model.gestures
        guard gestures.actAsMe != nil else { return }
        let pid = AgentPanePersonInput.postingPID(event)
        gestures.recordPosted(driver: AgentPaneActAsMe.Driver(pid: pid, path: pid.flatMap { eventSources.path(of: $0) }))
    }

    /// Return on the main keyboard is key code 36; the numeric keypad's Enter is 76.
    private static func isReturnKey(_ event: NSEvent) -> Bool {
        event.keyCode == 36 || event.keyCode == 76
    }

    /// A key that sends or presses a focused button: Return, keypad Enter, or Space (key code 49), which activates the
    /// focused Send button from the keyboard. The press Set Up takes (``AgentPaneUserGestures/record(click:press:)``).
    static func isPressKey(_ event: NSEvent) -> Bool {
        // Shift- or Option-Return writes a new line, never a send; a modified Space types, never presses.
        let modifiers = event.modifierFlags.intersection([.shift, .option, .control, .command])
        return (isReturnKey(event) && modifiers.isDisjoint(with: [.shift, .option])) || (event.keyCode == 49 && modifiers.isEmpty)
    }
}
