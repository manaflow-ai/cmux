import CmuxNextCompat
import CmuxNextWakeups
import GhosttyNextKit

/// The one owner of a closed pane's Ghostty surface: it frees the surface and then releases its
/// bridge, on the main thread, after the surface's output lane has stopped
/// (``TerminalOutputLane/close(then:)``). The view's deinit hands this on and does not wait,
/// so closing a pane never blocks the main thread on the lane. Main-actor isolated, so it is
/// `Sendable`: the lane only carries it back to the main thread.
@MainActor final class TerminalSurfaceTeardown {
    private var surface: ghostty_surface_t?
    private var bridge: Unmanaged<SurfaceBridge>?

    init(surface: ghostty_surface_t?, bridge: Unmanaged<SurfaceBridge>) {
        self.surface = surface
        self.bridge = bridge
    }

    /// Frees the surface. Ghostty no longer needs its view here: the Metal renderer read the
    /// `nsview` only when it created its layer, and callbacks reach the view through the bridge's
    /// weak reference, which is nil by now.
    func run() {
        if let surface {
            self.surface = nil
            ghostty_surface_free(surface)
        }
        if let bridge {
            self.bridge = nil
            // Released after free: free joins the IO thread that reads the bridge.
            bridge.release()
        }
    }
}

/// Thread-safe one-shot teardown slot for `TerminalSurfaceView`. Explicit `@MainActor tearDownSurface()`
/// runs synchronously; `nonisolated deinit` drains off-main releases onto the lane or `@MainActor`
/// so Ghostty surfaces, bridges, and Secure Event Input never leak if a view is released off-main.
nonisolated final class TerminalSurfaceTeardownSlot: Sendable {
    private nonisolated struct State: Sendable {
        var teardown: TerminalSurfaceTeardown?
        var lane: TerminalOutputLane?
        var viewID: ObjectIdentifier?
    }

    private let state = Mutex(State())

    nonisolated func set(teardown: TerminalSurfaceTeardown, lane: TerminalOutputLane?, viewID: ObjectIdentifier) {
        state.withLock { $0 = State(teardown: teardown, lane: lane, viewID: viewID) }
    }

    @MainActor func drainOnMain() {
        let taken = state.withLock { current -> State in
            defer { current = State() }
            return current
        }
        if let viewID = taken.viewID { TerminalSecureInput.release(id: viewID) }
        guard let teardown = taken.teardown else { return }
        if let lane = taken.lane { lane.close(then: teardown) } else { teardown.run() }
    }

    nonisolated func drainOnDeinit() {
        let taken = state.withLock { current -> State in
            defer { current = State() }
            return current
        }
        let viewID = taken.viewID
        if let lane = taken.lane, let teardown = taken.teardown {
            lane.close(then: teardown)
            if let viewID { MainDelivery().run { TerminalSecureInput.release(id: viewID) } }
        } else if taken.teardown != nil || viewID != nil {
            let teardown = taken.teardown
            MainDelivery().run {
                if let viewID { TerminalSecureInput.release(id: viewID) }
                teardown?.run()
            }
        }
    }
}
