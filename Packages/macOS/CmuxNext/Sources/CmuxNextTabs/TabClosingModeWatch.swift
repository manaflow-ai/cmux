import AppKit
import CmuxNextDesign
import CmuxNextWakeups

// Chrome's mouse closing mode exit (tab_container_impl.cc L1418-1474, mouse_watcher.cc L26): after a
// mouse close the tabs keep their widths until the pointer has left the strip extended by
// `closingModeBelowPad` below and `closingModeTrailingPad` past its trailing edge, then
// `closingModeExitDelay` passes (a return cancels it), or the mouse is pressed outside the strip. Then
// the tabs resize on the close tween. The strip holds one watch while it is in closing mode.
@MainActor final class TabClosingModeWatch {
    private weak var strip: TabStripView?
    /// Mouse closing mode ends `closingModeExitDelay` after the pointer leaves the strip's extended
    /// area; the monitor follows it outside the strip meanwhile.
    private let exitTimer = DemandTimer(owner: "TabStrip.closingModeExit")
    private var exitMonitor: Any?
    private var exitGlobalMonitor: Any?
    /// The extended closing-mode area while the pointer is outside the strip, on the window's content
    /// view (AppKit clips a tracking area to its view's bounds, and the pad lies outside the strip).
    private var trackingArea: NSTrackingArea?
    private weak var trackingHost: NSView?

    /// The content width the strip's scroll stays clamped to in closing mode (``TabStripView/scrollContentWidth``): the
    /// strip as wide as before the closes, so a close in an overflowed strip scrolled to its end leaves the scroll where
    /// it was and the next tab slides under the pointer, its trailing room empty until the mode ends. nil: not held.
    private(set) var scrollExtent: CGFloat?
    /// The selection moved in closing mode to a tab the strip did not scroll to (the mode holds the scroll): the exit reveals it.
    var revealsSelectionOnExit = false

    init(strip: TabStripView) { self.strip = strip }

    /// A mouse close of `id` in `result` (the layout before it): the scroll keeps the strip's width as it was. Closing the
    /// strip's last tab gives up that tab's width, so the scroll comes back by it and the tab left of it slides under the
    /// pointer, as a strip that fits lets its tabs grow back toward the pointer (``TabLayoutEngine/closingModeWidth(afterClosing:in:current:)``).
    func holdScroll(closing id: TabID, in result: TabLayoutResult) {
        guard let slot = result.slot(id) else { return }
        var extent = max(scrollExtent ?? 0, result.contentWidth)
        if result.slots.last(where: { $0.id != TabStripView.placeholderID })?.id == id { extent -= slot.width }
        scrollExtent = extent
    }

    /// The strip with Chrome's exit margins, in strip coordinates (flipped: y grows down).
    var area: CGRect {
        guard let strip else { return .zero }
        let g = strip.metrics.chrome, bounds = strip.bounds
        return CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width + g.closingModeTrailingPad,
                      height: bounds.height + g.closingModeBelowPad)
    }

    /// Whether the watch follows the pointer now (its monitors are installed).
    var isWatching: Bool { exitMonitor != nil }

    /// The pointer left the strip in closing mode: follow it until it leaves the extended area.
    func pointerLeft() {
        begin()
        pointerMoved(to: pointerInStrip)
    }

    /// Closing mode began (a mouse close): watch the pointer from now, as Chrome starts its mouse watcher
    /// with the mode (tab_container_impl.cc), not from the strip's exit event. An exit that never arrives
    /// (the strip's tracking area rebuilt under the pointer, a press forwarded from the pane, a drag in
    /// between) left the tabs at their held widths with the bar's other half empty until a tab opened
    /// (Leo 2026-11-24: "do we never expand out tab widths? ... why half of the space taken up by blank!?").
    /// The pointer is on the close button now, so nothing is decided here: the next move, press or exit
    /// of the extended area decides.
    func begin() {
        if exitMonitor == nil {
            exitMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown]) { [weak self] event in
                self?.pointerEvent(event)
                return event
            }
        }
        // Moves over other apps' windows or the desktop never reach a local monitor.
        if exitGlobalMonitor == nil {
            exitGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown]) { [weak self] event in
                MainActor.assumeIsolated { // main-proof: NSEvent.h: monitor handlers are called on the main thread
                    self?.pointerEvent(event, outsideApp: true)
                }
            }
        }
        installTracking()
    }

    /// The strip's tracking areas changed: the extended rect follows while it is installed.
    func updateTracking() {
        if trackingArea != nil { installTracking() }
    }

    /// A tracking area on the extended rect: leaving it starts the exit delay even when the pointer
    /// goes into a view that does not track movement (no mouseMoved reaches the monitor there). It lives
    /// on the window's content view, because AppKit clips a tracking area to its view's bounds and the
    /// pad (below and past the strip) lies outside the strip; the strip owns its events.
    private func installTracking() {
        removeTracking()
        guard let strip, let host = strip.window?.contentView else { return }
        let tracking = NSTrackingArea(rect: host.convert(area, from: strip), options: [.mouseEnteredAndExited, .activeAlways],
                                      owner: strip, userInfo: nil)
        host.addTrackingArea(tracking)
        trackingArea = tracking
        trackingHost = host
    }

    private func removeTracking() {
        if let trackingArea { trackingHost?.removeTrackingArea(trackingArea) }
        trackingArea = nil
        trackingHost = nil
    }

    /// Handles an enter or exit of the extended rect; false for any other tracking area's event. The
    /// pointer's own position decides (inside the pad cancels the exit, outside starts it).
    func trackingEvent(_ event: NSEvent, entered: Bool) -> Bool {
        // Screen hit-testing can deliver a move as a hover transition; only enter/exit events have tracking metadata.
        guard event.type == .mouseEntered || event.type == .mouseExited else { return false }
        guard let trackingArea, event.trackingArea === trackingArea else { return false }
        if entered { exitTimer.cancel() } else { pointerMoved(to: pointerInStrip) }
        return true
    }

    /// The pointer now, in strip coordinates, wherever it is on screen.
    private var pointerInStrip: CGPoint? {
        guard let strip else { return nil }
        return strip.window.map { strip.convert($0.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil) }
    }

    private func pointerEvent(_ event: NSEvent, outsideApp: Bool = false) {
        guard let strip else { return }
        let point = pointerInStrip
        if event.type != .mouseMoved, outsideApp || event.window !== strip.window || !(point.map(strip.bounds.contains) ?? false) {
            exit()
        } else {
            pointerMoved(to: point)
        }
    }

    private func pointerMoved(to point: CGPoint?) {
        guard let strip, strip.closingModeWidth != nil else { return end() }
        // A drag keeps the widths and the watch: the first move after it decides. Ending the watch here
        // left the mode on with nothing to end it.
        guard strip.drag == nil else { return exitTimer.cancel() }
        if let point, area.contains(point) {
            exitTimer.cancel()
        } else {
            let delay = strip.metrics.chrome.closingModeExitDelay
            exitTimer.scheduleIfIdle(after: .milliseconds(Int((delay * 1000).rounded()))) { @MainActor [weak self] in
                self?.exit()
            }
        }
    }

    /// The pointer came back into the strip: closing mode stays.
    func pointerReturned() {
        exitTimer.cancel()
    }

    /// Ends closing mode: the tabs resize to the full strip and the scroll comes back within it, on the close tween;
    /// a selection a close moved off screen comes into view with them.
    func exit() {
        let reveals = revealsSelectionOnExit
        end()
        guard let strip, strip.closingModeWidth != nil else { return }
        strip.closingModeWidth = nil
        strip.relayout(animated: !strip.reduceMotion, token: .tabClose, keepsSelectedInView: reveals)
    }

    func end() {
        scrollExtent = nil
        revealsSelectionOnExit = false
        exitTimer.cancel()
        if let exitMonitor { NSEvent.removeMonitor(exitMonitor) }
        if let exitGlobalMonitor { NSEvent.removeMonitor(exitGlobalMonitor) }
        exitMonitor = nil
        exitGlobalMonitor = nil
        removeTracking()
    }
}
