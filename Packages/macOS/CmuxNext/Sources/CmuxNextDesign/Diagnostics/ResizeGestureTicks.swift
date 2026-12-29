import AppKit
import CmuxNextCompat
import CmuxNextWakeups

/// The display ticks of a resize gesture (DEBUG and bench builds, the flight recorder `PerfRecorder`): one ``FrameClient``
/// of the key window's scheduler from a gesture's first step until no step began for 250 ms, recording each frame's
/// vsync, its refresh period and where the pointer is (`tick` records). With the steps' commits they give the
/// gesture's skipped frames (frames where the pointer moved and the edge did not). The client then goes idle, and the
/// gesture's end is recorded (``ResizeStepLog/endGesture()``).
@MainActor
final class ResizeGestureTicks {
    // singleton-allow: one gesture is on at a time (ResizeStepLog's), so one client ticks for it.
    static let shared = ResizeGestureTicks()

    private var client: FrameClient?
    private var gesture: UInt32 = 0

    private init() {}

    /// Ticks for `gesture` from the next frame (the client stays on if the gesture before it was still ticking).
    func start(gesture: UInt32) {
        self.gesture = gesture
        let client = client ?? FrameClient(owner: "perf.gesture_ticks", isAnimation: false,
                                           scheduler: { NSApp.keyWindow.map(FrameScheduler.forWindow) ?? .app }) { [weak self] tick in
            self?.tick(tick) ?? false
        }
        self.client = client
        client.activate()
    }

    private func tick(_ tick: FrameTick) -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        if ResizeStepLog.gestureIsOver(at: now) {
            ResizeStepLog.endGesture()
            return false
        }
        // A synthesized frame (the scheduler's stall deadline) is no vsync: the gesture's grid skips it.
        guard let period = tick.refreshInterval else { return true }
        let pointer = NSEvent.mouseLocation
        ResizeStepTimes.live.perfSink?.recordTick(time: UInt64(max(0, tick.timestamp) * 1_000_000_000), id: now,
                                                  gesture: gesture, periodMs: period * 1_000, pointerX: pointer.x, pointerY: pointer.y)
        return true
    }
}
