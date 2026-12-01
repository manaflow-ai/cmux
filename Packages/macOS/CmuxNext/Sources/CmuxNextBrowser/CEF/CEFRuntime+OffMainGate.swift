import CmuxNextDesign
import CmuxNextWakeups
import Darwin

/// The first-frame gate as the off-main framework map and launch prep wait for it.
///
/// They used to await ``waitForInitializeGate(_:)``, a main-actor function: the map then began one main-thread turn
/// after the gate opened, and the main thread is busiest right then (the first frame's open), so in the
/// restart-to-chat bench `cef.step.map_waited_first_frame` came ~54 ms after `first_frame.open_done` and the map
/// done ~100 ms after it. Here the wait resumes on the pool from the gate's own callback.
extension CEFRuntime {
    /// Returns on the pool as soon as `gate` opens: the time it opened (`CLOCK_UPTIME_RAW`) when it waited, nil when
    /// the gate was nil or already open.
    @concurrent nonisolated static func waitOffMain(for gate: FirstFrameGate?) async -> UInt64? {
        guard let gate else { return nil }
        let waited = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            MainDelivery().run {
                if gate.isOpen { done.resume(returning: false) } else { gate.whenOpenFirst { done.resume(returning: true) } }
            }
        }
        return waited ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : nil
    }

    /// Records a start step taken off the main thread at `uptimeNanos`, without waiting for the main thread.
    nonisolated static func markOffMain(_ name: String, at uptimeNanos: UInt64) {
        MainDelivery().run { CEFStartSteps.shared.point(name, at: uptimeNanos) }
    }

    /// Returns once `gate` is open (at once when nil or open; true when it waited), ahead of the gate's other launch work (``FirstFrameGate/openedFirst()``).
    static func waitForInitializeGate(_ gate: FirstFrameGate?) async -> Bool {
        guard let gate, !gate.isOpen else { return false }
        await gate.openedFirst()
        return true
    }
}
