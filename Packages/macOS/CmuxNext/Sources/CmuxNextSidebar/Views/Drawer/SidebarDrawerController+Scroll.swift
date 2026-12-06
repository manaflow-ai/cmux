import AppKit
import CmuxNextDesign

/// Window-level trackpad horizontal swipe tracking for ``SidebarDrawerController``.
///
/// Capturing `.scrollWheel` events via a local window monitor guarantees that once a 1:1 drawer
/// gesture begins inside the sidebar, every `.changed`, `.ended`, `.cancelled`, and `.momentum`
/// event stays bound to the drawer even as `drawerView` slides underneath the pointer.
extension SidebarDrawerController {
    func windowChanged(_ window: NSWindow?) {
        scrollMonitor?.remove()
        scrollMonitor = nil
        if pager != nil, let container {
            let drawerW = container.model.drawer.resolvedWidth(baseSidebarWidth: container.model.width)
            releaseDrag(drawerWidth: drawerW, time: ProcessInfo.processInfo.systemUptime)
        }
        gesture.reset()
        guard let window else { return }
        let token = DrawerScrollMonitorToken()
        token.value = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self, weak window] event in
            guard let self, let window else {
                token.remove()
                return event
            }
            return self.handleMonitoredScroll(event, in: window)
        }
        scrollMonitor = token
    }

    private func handleMonitoredScroll(_ event: NSEvent, in window: NSWindow) -> NSEvent? {
        guard event.window === window, event.hasPreciseScrollingDeltas,
              let container, !container.model.isHidden, container.model.style != .rail,
              !container.isHiddenOrHasHiddenAncestor else {
            if pager != nil, let container {
                let drawerW = container.model.drawer.resolvedWidth(baseSidebarWidth: container.model.width)
                releaseDrag(drawerWidth: drawerW, time: event.timestamp)
            }
            gesture.reset()
            return event
        }

        let phase = Self.gesturePhase(of: event)
        let local = container.convert(event.locationInWindow, from: nil)
        let inside = container.bounds.contains(local)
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
        return idx == 0
    }

    func beginDrag(initialDeltaX: CGFloat, drawerWidth: CGFloat, time: TimeInterval) {
        guard let container else { return }
        stopSettle()
        pager = SidebarDrawerPager(isOpen: container.model.drawer.isOpen, initialProgress: progress)
        samples = [(time, initialDeltaX)]
        ownsWidthAnimation = true
        container.isWidthAnimating = true
        updateVisibility(settled: false)
        applyDrag(deltaX: initialDeltaX, drawerWidth: drawerWidth)
    }

    func continueDrag(deltaX: CGFloat, drawerWidth: CGFloat, time: TimeInterval) {
        if pager == nil {
            beginDrag(initialDeltaX: deltaX, drawerWidth: drawerWidth, time: time)
            return
        }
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
