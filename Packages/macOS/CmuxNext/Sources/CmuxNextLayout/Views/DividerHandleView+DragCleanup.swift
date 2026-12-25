import AppKit
import CmuxNextDesign
import CmuxNextWakeups

/// Drag-time event monitoring and deactivation/orphaned-release cleanup for ``DividerHandleView``:
/// app deactivation (Cmd-Tab) or an orphaned release/stale press cancels the drag cleanly so
/// `isDragging`, `keyMonitor`, `model.isGestureActive`, and `screen.resizeGestureReleased()` never leak.
extension DividerHandleView {
    var hasDragMonitor: Bool { keyMonitor != nil || deactivateToken != nil }

    func startKeyMonitor() {
        stopKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged, .leftMouseUp, .leftMouseDown]) { [weak self] event in
            guard let self else { return event }
            return self.dragMonitorSaw(event)
        }
        if let window {
            deactivateToken = (window, window.addAppDeactivateObserver { [weak self] in self?.cancelOperation(nil) })
        }
    }

    /// One event the drag monitor sees; nil when Escape cancelled the drag.
    func dragMonitorSaw(_ event: NSEvent) -> NSEvent? {
        guard isDragging else { return event }
        switch event.type {
        case .flagsChanged:
            flagsChanged(with: event)
            return event
        case .keyDown:
            // Escape cancels the drag and goes no further; other keys go on as usual.
            if event.keyCode == 53 { cancelOperation(nil) }
            return event.keyCode == 53 ? nil : event
        case .leftMouseDown:
            // A press while this handle still thinks it is dragging: the old press lost its release.
            cancelOperation(nil)
            return event
        case .leftMouseUp:
            // One turn after the release's dispatch: if `mouseUp` never reached this handle and the button is up, cancel.
            MainDelivery().later { [weak self] in self?.cancelIfOrphanedRelease() }
            return event
        default:
            return event
        }
    }

    /// A release went elsewhere and its dispatch is over: a drag still alive with the button up cancels cleanly.
    func cancelIfOrphanedRelease() {
        guard isDragging, !leftButtonIsDown() else { return }
        cancelOperation(nil)
    }

    func stopKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let token = deactivateToken { token.window.removeAppDeactivateObserver(token.id) }
        deactivateToken = nil
    }
}
