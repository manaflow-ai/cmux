import AppKit
import CmuxNextDesign
import CmuxNextWakeups

/// Window-level trackpad horizontal swipe tracking for ``SidebarDrawerController``.
///
/// Capturing `.scrollWheel` events via a local window monitor guarantees that once a 1:1 drawer
/// gesture begins inside the sidebar, every `.changed`, `.stationary`, `.ended`, `.cancelled`, and
/// `.momentum` event stays bound to the drawer even as `drawerView` slides underneath the pointer.
extension SidebarDrawerController {
    func windowChanged(_ window: NSWindow?) {
        scrollMonitor?.remove()
        scrollMonitor = nil
        dragWatchdog.cancel()
        if pager != nil, let container {
            let drawerW = container.model.drawer.resolvedWidth(baseSidebarWidth: container.model.width)
            releaseDrag(drawerWidth: drawerW, time: ProcessInfo.processInfo.systemUptime)
        }
        gesture.reset()
        guard let window else { return }
        let token = DrawerScrollMonitorToken()
        // The closure holds the token strongly: a window closed without `viewDidMoveToWindow(nil)` releases the
        // controller, and the next scroll event then removes the monitor instead of running it until quit.
        token.value = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self, weak window, token] event in
            guard let self, let window else {
                token.remove()
                return event
            }
            return self.handleMonitoredScroll(event, in: window)
        }
        scrollMonitor = token
    }

    private func armDragWatchdog() {
        dragWatchdog.schedule(after: .milliseconds(2500)) { @MainActor [weak self] in
            self?.releaseActiveDragIfInterrupted()
        }
    }

    private func releaseActiveDragIfInterrupted() {
        guard pager != nil, let container else { return }
        gesture.reset()
        let drawerW = container.model.drawer.resolvedWidth(baseSidebarWidth: container.model.width)
        releaseDrag(drawerWidth: drawerW, time: ProcessInfo.processInfo.systemUptime)
    }

    private func handleMonitoredScroll(_ event: NSEvent, in window: NSWindow) -> NSEvent? {
        guard let eventWindow = event.window,
              eventWindow === window || eventWindow.parent === window else {
            return event
        }
        guard event.hasPreciseScrollingDeltas else { return event }
        guard let container, !container.model.isHidden, container.model.style != .rail,
              !container.model.isFloating, !container.isHiddenOrHasHiddenAncestor else {
            if pager != nil, let container {
                snap()
                container.apply()
            } else {
                gesture.reset()
            }
            return event
        }

        let phase = Self.gesturePhase(of: event)
        let inside = eventWindow === window && hitRectContains(windowPoint: event.locationInWindow, in: container)
        let action = gesture.handle(
            phase: phase,
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY,
            insideSidebar: inside,
            canStartDrawer: { sumX in self.canStartDrawerSwipe(sumX: sumX, in: container) },
            canCatchAnimation: settleMotion?.isRunning == true
        )

        let drawerW = container.model.drawer.resolvedWidth(baseSidebarWidth: container.model.width)
        switch action {
        case .passThrough:
            return event
        case .consume:
            if pager != nil { armDragWatchdog() }
            return nil
        case let .beginDrawer(deltaX):
            beginDrag(initialDeltaX: deltaX, drawerWidth: drawerW, time: event.timestamp)
            return nil
        case let .dragDrawer(deltaX):
            continueDrag(deltaX: deltaX, drawerWidth: drawerW, time: event.timestamp)
            return nil
        case .endDrawer:
            releaseDrag(drawerWidth: drawerW, time: event.timestamp)
            return nil
        }
    }

    private func hitRectContains(windowPoint: NSPoint, in container: SidebarContainerView) -> Bool {
        let local = container.convert(windowPoint, from: nil)
        var rect = container.bounds
        let reach = container.visualPaneReach
        if reach > 0 {
            if container.side == .left {
                rect.size.width += reach
            } else {
                rect.origin.x -= reach
                rect.size.width += reach
            }
        }
        return rect.contains(local)
    }

    private func canStartDrawerSwipe(sumX: CGFloat, in container: SidebarContainerView) -> Bool {
        if container.model.drawer.isOpen || progress > 0.001 {
            return true
        }
        let openingDelta = container.side == .right ? -sumX : sumX
        guard openingDelta > 0 else { return false }
        let sidebar = container.sidebarView
        guard sidebar.design.sidebarSections.showSpaces else { return true }
        let list = container.model.profiles.map(\.id)
        guard list.count > 1, let active = container.model.activeProfileID,
              let idx = list.firstIndex(of: active) else {
            return true
        }
        return container.side == .right ? idx == list.count - 1 : idx == 0
    }

    func beginDrag(initialDeltaX: CGFloat, drawerWidth: CGFloat, time: TimeInterval) {
        guard let container else { return }
        stopSettle()
        container.widthMotion.stop()
        container.widthLeg = nil
        pager = SidebarDrawerPager(isOpen: container.model.drawer.isOpen, initialProgress: progress)
        samples = [(time, initialDeltaX)]
        ownsWidthAnimation = true
        container.isWidthAnimating = true
        updateVisibility(settled: false)
        armDragWatchdog()
        applyDrag(deltaX: initialDeltaX, drawerWidth: drawerWidth)
    }

    func continueDrag(deltaX: CGFloat, drawerWidth: CGFloat, time: TimeInterval) {
        if pager == nil {
            beginDrag(initialDeltaX: deltaX, drawerWidth: drawerWidth, time: time)
            return
        }
        armDragWatchdog()
        samples.append((time, deltaX))
        samples.removeAll { time - $0.time > 0.1 }
        applyDrag(deltaX: deltaX, drawerWidth: drawerWidth)
    }

    private func applyDrag(deltaX: CGFloat, drawerWidth: CGFloat) {
        guard let container, var active = pager else { return }
        active.drag(by: deltaX, width: drawerWidth, side: container.side)
        pager = active
        progress = active.progress
        let baseW = container.model.width
        let width = baseW + (drawerWidth - baseW) * progress
        container.widthConstraint.constant = width
        container.targetWidth = width
        applyGeometry(progress: progress, drawerWidth: drawerWidth, containerWidth: width)
    }

    func releaseDrag(drawerWidth: CGFloat, time: TimeInterval) {
        dragWatchdog.cancel()
        guard let container, let active = pager else { return }
        pager = nil
        samples.removeAll { time - $0.time > 0.1 }
        let span = (samples.last?.time ?? 0) - (samples.first?.time ?? 0)
        let velocity: CGFloat = if span > 0.001 {
            samples.dropFirst().reduce(0) { $0 + $1.dx } / span
        } else {
            0
        }
        let open = active.targetOpen(velocity: velocity, width: drawerWidth, side: container.side)
        samples = []
        if container.model.drawer.isOpen != open {
            container.model.drawer.isOpen = open
        }
        animate(toOpen: open)
    }

    private static func gesturePhase(of event: NSEvent) -> SidebarDrawerScrollGesture.Phase {
        if !event.momentumPhase.isEmpty {
            if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) { return .momentumEnded }
            if event.momentumPhase.contains(.began) { return .momentumBegan }
            return .momentumChanged
        }
        if event.phase.contains(.mayBegin) { return .mayBegin }
        if event.phase.contains(.began) { return .began }
        if event.phase.contains(.changed) { return .changed }
        if event.phase.contains(.stationary) { return .stationary }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) { return .ended }
        return .none
    }
}

final class DrawerScrollMonitorToken {
    var value: Any?

    func remove() {
        if let value { NSEvent.removeMonitor(value) }
        value = nil
    }
}
