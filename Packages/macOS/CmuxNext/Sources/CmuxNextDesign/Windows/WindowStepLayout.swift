public import AppKit

/// A window live resize lays its workspace out once per displayed frame, not once per mouse event.
///
/// AppKit runs a live resize step per mouse event: `setFrame` lays the window's views out synchronously inside it
/// (`NSPerformVisuallyAtomicChange`), and the step's Core Animation transaction commits only when the run loop next
/// waits. When the next event is already queued (input at 120 Hz, or a step longer than the gap between events), the
/// next step begins before anything committed, so every layout but the last of such a run is never shown. With eight
/// any-content panes a step laid out for ~8 ms (Debug), steps chained 2-7 per commit, and the window edge missed a third
/// of the display's refreshes (rl-atomic floor, 2026-12-15).
///
/// Inside ``step(_:_:)`` a view that asks ``defers(_:)`` skips its layout and is marked to lay out again after `setFrame`
/// returns: the window's display-cycle layout pass, which runs before the transaction commits, lays it out once at the
/// newest size, in the same transaction as the window's new frame. Out of a live resize, and with
/// `CMUX_NEXT_LIVE_RESIZE_LAYOUT=each_step`, every step lays out as AppKit asks.
@MainActor
public enum WindowStepLayout {
    /// Whether steps defer (the launch's `CMUX_NEXT_LIVE_RESIZE_LAYOUT`; tests set it).
    public static var isOn = ProcessInfo.processInfo.environment["CMUX_NEXT_LIVE_RESIZE_LAYOUT"] != "each_step"

    /// The window whose live resize step runs now (nil: none; held only for the step's `setFrame`), and the event it
    /// handles: a step is open only while that event is (an exception AppKit caught inside `setFrame` skips the step's
    /// end; the next event's step ends it, and its views lay out again).
    private static var stepping: NSWindow?
    private static var steppingEvent: NSEvent?
    /// The views that skipped their layout in the running step, marked again when it ends.
    private static var deferred: [Weak] = []

    private struct Weak { weak var view: NSView? }

    /// Runs `setFrame`, a live resize step of `window`, with the layout of the views that defer left to the display
    /// cycle; out of a live resize, inside another step, or with deferral off, only runs it.
    public static func step(_ window: NSWindow, _ setFrame: () -> Void) {
        guard begin(window) else { return setFrame() }
        setFrame()
        endStep()
    }

    /// Opens a step of `window` (false: none opens), after ending one whose event is gone.
    static func begin(_ window: NSWindow) -> Bool {
        if stepping != nil, !isCurrent { endStep() }
        guard isOn, stepping == nil, window.inLiveResize else { return false }
        stepping = window
        steppingEvent = currentEvent()
        return true
    }

    /// The event AppKit handles now (tests replace it).
    static var currentEvent: () -> NSEvent? = { NSApplication.shared.currentEvent }

    /// True when `view` lays out inside its window's live resize step: it skips this layout and lays out again in the
    /// display cycle (``step(_:_:)``). Call at the top of `layout()`, after `super.layout()`.
    public static func defers(_ view: NSView) -> Bool {
        guard let stepping, view.window === stepping, isCurrent else { return false }
        if !deferred.contains(where: { $0.view === view }) { deferred.append(Weak(view: view)) }
        return true
    }

    private static var isCurrent: Bool { currentEvent() === steppingEvent }

    private static func endStep() {
        stepping = nil
        steppingEvent = nil
        let views = deferred
        deferred.removeAll(keepingCapacity: true)
        for entry in views { entry.view?.needsLayout = true }
    }
}
