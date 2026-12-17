import AppKit

/// Which of the helper's windows cmux's input goes to: the pane's own, or a popover, a sheet or an alert the helper
/// has over the pane (``RemoteLayerOverlays``). cmux sends one stream for the pane, in pane coordinates; the helper's
/// windows all ignore the real pointer, so this is the only way any of them hears of it.
extension RemoteLayerInput {
    /// A pointer event's window, its point in that window, and the point on screen.
    typealias Routed = (window: NSWindow, point: NSPoint, screen: NSPoint)

    /// Where a pointer event at a pane point (points from the pane's top left) goes: the overlay in front under it,
    /// else the pane's view; nowhere when a sheet or an alert blocks the pane and the point is outside it.
    func route(x: Double, y: Double) -> Routed? {
        let panePoint = window.windowPoint(x: x, y: y)
        guard let overlays, !overlays.windows.isEmpty else { return (window, panePoint, window.convertPoint(toScreen: panePoint)) }
        let screen = window.convertPoint(toScreen: panePoint)
        if let overlay = overlays.window(at: screen) { return (overlay, overlay.convertPoint(fromScreen: screen), screen) }
        return overlays.blocksPane ? nil : (window, panePoint, screen)
    }

    /// The window that takes keys and text: the overlay with the keyboard, else the pane's.
    var keyWindow: NSWindow { overlays?.keyTarget ?? window }

    /// The pointer moved: the window it left gets its exits, the one it is over its enters and moves, and the tooltip
    /// under it starts to wait.
    func pointerMoved(to target: Routed?, flags: NSEvent.ModifierFlags, timestamp: TimeInterval) {
        if let old = hovered, old !== target?.window {
            hover(for: old).exited(flags: flags, timestamp: timestamp)
            if let next = target?.window { hover(for: next).forgetCursor() }
        }
        hovered = target?.window
        guard let target else {
            tooltips?.exited()
            return
        }
        hover(for: target.window).moved(to: target.point, flags: flags, timestamp: timestamp)
        tooltips?.moved(in: target.window, to: target.point, screen: target.screen)
    }

    /// The pointer left the pane.
    func pointerExited(flags: NSEvent.ModifierFlags, timestamp: TimeInterval) {
        if let old = hovered { hover(for: old).exited(flags: flags, timestamp: timestamp) }
        hovered = nil
        tooltips?.exited()
    }

    /// The hover of one of the helper's windows: the pane's own, or one made for an overlay the first time the
    /// pointer is over it. An overlay that closed takes its hover with it.
    func hover(for target: NSWindow) -> RemoteLayerHover {
        if target === window { return hover }
        overlayHovers = overlayHovers.filter { $0.value.window() != nil }
        if let known = overlayHovers[ObjectIdentifier(target)] { return known.hover }
        let made = RemoteLayerHover(window: target)
        made.onCursor = { [weak self] in self?.hover.onCursor?($0) }
        made.frozen = tracking
        overlayHovers[ObjectIdentifier(target)] = ({ [weak target] in target }, made)
        return made
    }
}
