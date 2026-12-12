import CoreGraphics

/// Pure state machine for the sidebar drawer's window-level trackpad horizontal swipe monitor.
///
/// Tracking at the window monitor instead of individual subviews prevents AppKit scroll hit-test
/// handoffs from dropping `.changed` / `.ended` events when the drawer slides underneath the
/// stationary pointer mid-swipe.
nonisolated struct SidebarDrawerScrollGesture: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case mayBegin
        case began
        case changed
        case stationary
        case ended
        case momentumBegan
        case momentumChanged
        case momentumEnded
        case none
    }

    enum Action: Equatable, Sendable {
        /// Pass the event through untouched to AppKit / underlying scroll views.
        case passThrough
        /// Swallow the event (e.g. stationary pause or trailing momentum) without moving the drawer.
        case consume
        /// Lock the gesture to the drawer and apply the accumulated horizontal delta immediately.
        case beginDrawer(deltaX: CGFloat)
        /// Continue dragging the active drawer gesture by `deltaX`.
        case dragDrawer(deltaX: CGFloat)
        /// Finish the active drawer gesture and settle open or closed.
        case endDrawer
    }

    private enum State: Equatable, Sendable {
        case idle
        case undecided(sumX: CGFloat, sumY: CGFloat)
        case drawer
        case consumeMomentum
        case passthrough
    }

    private var state: State = .idle

    var isDrivingDrawer: Bool { state == .drawer }

    mutating func reset() {
        state = .idle
    }

    mutating func handle(
        phase: Phase,
        deltaX: CGFloat,
        deltaY: CGFloat,
        insideSidebar: Bool,
        canStartDrawer: (_ sumX: CGFloat) -> Bool,
        canCatchAnimation: Bool
    ) -> Action {
        switch phase {
        case .mayBegin:
            if state == .drawer {
                state = .idle
                return .endDrawer
            }
            if insideSidebar {
                state = .undecided(sumX: 0, sumY: 0)
            } else {
                state = .passthrough
            }
            return .passThrough

        case .began:
            if state == .drawer {
                state = .idle
                return .endDrawer
            }
            guard insideSidebar else {
                state = .passthrough
                return .passThrough
            }
            state = .undecided(sumX: deltaX, sumY: deltaY)
            return evaluateUndecided(sumX: deltaX, sumY: deltaY, canStartDrawer: canStartDrawer, canCatchAnimation: canCatchAnimation)

        case .stationary:
            switch state {
            case .drawer, .consumeMomentum:
                return .consume
            case .undecided, .passthrough, .idle:
                return .passThrough
            }

        case .changed:
            switch state {
            case .drawer:
                return .dragDrawer(deltaX: deltaX)
            case let .undecided(sumX, sumY):
                let nx = sumX + deltaX
                let ny = sumY + deltaY
                state = .undecided(sumX: nx, sumY: ny)
                return evaluateUndecided(sumX: nx, sumY: ny, canStartDrawer: canStartDrawer, canCatchAnimation: canCatchAnimation)
            case .passthrough:
                return .passThrough
            case .consumeMomentum, .idle:
                // A non-momentum `.changed` means any prior zero-momentum gesture has finished.
                state = .idle
                guard insideSidebar else { return .passThrough }
                state = .undecided(sumX: deltaX, sumY: deltaY)
                return evaluateUndecided(sumX: deltaX, sumY: deltaY, canStartDrawer: canStartDrawer, canCatchAnimation: canCatchAnimation)
            }

        case .ended:
            switch state {
            case .drawer:
                state = .consumeMomentum
                return .endDrawer
            case .consumeMomentum:
                state = .idle
                return .consume
            case .undecided, .passthrough, .idle:
                state = .idle
                return .passThrough
            }

        case .momentumBegan, .momentumChanged:
            switch state {
            case .drawer:
                state = .consumeMomentum
                return .endDrawer
            case .consumeMomentum:
                return .consume
            case .undecided, .passthrough, .idle:
                return .passThrough
            }

        case .momentumEnded:
            switch state {
            case .drawer:
                state = .idle
                return .endDrawer
            case .consumeMomentum:
                state = .idle
                return .consume
            case .undecided, .passthrough, .idle:
                state = .idle
                return .passThrough
            }

        case .none:
            if state == .drawer {
                state = .idle
                return .endDrawer
            }
            return .passThrough
        }
    }

    private mutating func evaluateUndecided(
        sumX: CGFloat,
        sumY: CGFloat,
        canStartDrawer: (_ sumX: CGFloat) -> Bool,
        canCatchAnimation: Bool
    ) -> Action {
        let absX = abs(sumX)
        let absY = abs(sumY)
        // Clearly sideways before the drawer takes the gesture: a vertical list scroll that starts a little
        // sideways (dx 2, dy 1) stays a scroll.
        if absX >= 5, absX > absY * 1.5 {
            if canCatchAnimation || canStartDrawer(sumX) {
                state = .drawer
                return .beginDrawer(deltaX: sumX)
            }
            state = .passthrough
            return .passThrough
        }
        if absY >= 3, absY >= absX {
            state = .passthrough
            return .passThrough
        }
        return .passThrough
    }
}
