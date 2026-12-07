import AppKit
import Foundation
import QuartzCore

/// A resize step's own Core Animation commit, timed where it runs: the live-resize log's `step_ca_display` and
/// `step_ca_commit` lines, in ms since the step began (``ResizeStepLog``), and the flight recorder's phases of the same
/// names (DEBUG and bench builds; a phase record's time is when the commit displayed or ended, not when it was told).
///
/// From macOS 26 AppKit's update cycle flushes the main thread's transaction from an entry observer of the event
/// loop's next run, before that run's timers and sources (the CEF pump among them). The step log's `step_precommit`
/// and `step_commit` are beforeWaiting observers, so they come after that work. macOS has no public commit handler,
/// so a ``CommitProbe`` in the step's window times the commit: `step_ca_display` when Core Animation displays the probe
/// inside the commit (after AppKit's layout and display of the window, before the commit's pre-commit handlers, where
/// Chromium's `CATransactionCoordinator` holds a commit), and `step_ca_commit` when the first main run-loop block after
/// the commit runs (an upper bound of the commit's end, before the run's timers and sources). Armed only while someone
/// streams the log or the flight recorder records.
@MainActor
final class ResizeCommitMarks {
    // singleton-allow: one probe layer for every window's resize steps (it follows the step's window).
    static let shared = ResizeCommitMarks()

    /// The steps armed since the probe last displayed: one, unless a step was cut before its transaction committed
    /// (then they share the commit).
    private var armed: [(kind: ResizeStepTimes.StepKind, step: UInt64, gesture: UInt32, start: UInt64)] = []
    /// The content layer of the last step's window: a divider step (a display-link frame) may begin with no event.
    private weak var host: CALayer?
    private lazy var probe = CommitProbe { [weak self] displayed, ended in self?.committed(displayed: displayed, ended: ended) }

    private init() {}

    /// Times the commit of the transaction open now for step `step` (begun at `start`, uptime ns), in the window of the
    /// event being handled, else the last step's window. No window, no marks.
    func arm(kind: ResizeStepTimes.StepKind, step: UInt64, gesture: UInt32, start: UInt64) {
        if let layer = (NSApp.currentEvent?.window ?? NSApp.keyWindow)?.contentView?.layer { host = layer }
        guard let host else { return }
        // A probe whose host no longer commits never displays: the oldest steps go, so the list stays bounded.
        if armed.count >= Self.armedLimit { armed.removeFirst(armed.count - Self.armedLimit + 1) }
        armed.append((kind, step, gesture, start))
        probe.mark(in: host)
    }

    /// Steps kept waiting for one commit: a step cut before its commit shares it, so a few at most.
    static let armedLimit = 64

    /// The step log stopped (a Release build no longer streamed): the probe leaves its window and nothing waits.
    func disarm() {
        armed.removeAll(keepingCapacity: true)
        probe.remove()
    }

    private func committed(displayed: CFTimeInterval, ended: CFTimeInterval) {
        let steps = armed
        armed.removeAll(keepingCapacity: true)
        for open in steps {
            mark(open, "step_ca_display", displayed)
            mark(open, "step_ca_commit", ended)
        }
    }

    /// `at` is `CACurrentMediaTime()` seconds, the clock of `start` (uptime ns).
    private func mark(_ open: (kind: ResizeStepTimes.StepKind, step: UInt64, gesture: UInt32, start: UInt64), _ phase: String,
                      _ at: CFTimeInterval) {
        let time = UInt64(max(0, at) * 1_000_000_000)
        let ms = (Double(time) - Double(open.start)) / 1_000_000
        ResizeStepLog.commitMark(open.kind, step: open.step, gesture: open.gesture, phase: phase, ms: ms, at: time)
    }
}
