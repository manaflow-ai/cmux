import CmuxRemoteLayerWire
import Dispatch

/// Pointer motion from cmux, coalesced: a burst of moves or drags is replayed once, at its newest point, as the window
/// server coalesces a pointer's own events. A view that draws slower than the pointer moves then draws the newest point
/// instead of falling further behind with every event (a slider dragged fast trailed the pointer by up to 70 ms when
/// every drag was replayed, 2026-12-11). Clicks, keys and the rest are never coalesced, and come after the motion that
/// came before them.
struct RemoteLayerMotionBurst {
    /// The newest motion not replayed yet.
    private(set) var pending: RemoteLayerMessage.Mouse?

    /// A move or a drag: what ``hold(_:)`` takes.
    static func isMotion(_ mouse: RemoteLayerMessage.Mouse) -> Bool {
        mouse.kind == .moved || mouse.kind == .dragged
    }

    /// Holds motion `mouse` in place of the pending one. Returns the pending one when it must be replayed first (a
    /// move after a drag, another button's drag: a transition is never lost), and whether this starts a burst (the
    /// caller schedules its replay then).
    mutating func hold(_ mouse: RemoteLayerMessage.Mouse) -> (replayFirst: RemoteLayerMessage.Mouse?, starts: Bool) {
        var first: RemoteLayerMessage.Mouse?
        if let held = pending, held.kind != mouse.kind || held.button != mouse.button {
            first = held
            pending = nil
        }
        let starts = pending == nil
        pending = mouse
        return (first, starts)
    }

    /// The motion to replay now, if any; its ack covers every motion it stood for (an ack counts up to its seq).
    mutating func take() -> RemoteLayerMessage.Mouse? {
        defer { pending = nil }
        return pending
    }
}

/// How often the helper sends its accessibility tree while its view changes.
enum RemoteLayerAccessibilityPacing {
    /// The tree at most this often while the view changes (a drag changes it every frame): walking it took 30 to 50%
    /// of the helper's main thread when it went after every input.
    static let interval = DispatchTimeInterval.milliseconds(250)

    /// When the tree may go next: nil now, else the later of the end of a live resize (its tree goes once the resize
    /// stops) and `interval` after the last tree sent.
    static func wait(now: DispatchTime, resizeQuiet: DispatchTime?, lastSent: DispatchTime?) -> DispatchTime? {
        [resizeQuiet, lastSent.map { $0 + interval }].compactMap { $0 }.filter { $0 > now }.max()
    }
}
