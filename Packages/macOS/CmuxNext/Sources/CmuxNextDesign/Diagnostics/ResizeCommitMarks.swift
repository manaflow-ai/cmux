import AppKit
import Foundation
import QuartzCore
import os

/// A resize step's own Core Animation commit, timed where it runs: the live-resize log's `step_ca_display` and
/// `step_ca_commit` lines, in ms since the step began (``ResizeStepLog``).
///
/// From macOS 26 AppKit's update cycle flushes the main thread's transaction from an entry observer of the event
/// loop's next run, before that run's timers and sources (the CEF pump among them). The step log's `step_precommit`
/// and `step_commit` are beforeWaiting observers, so they come after that work. macOS has no public commit handler,
/// so a ``CommitProbe`` in the step's window times the commit: `step_ca_display` when Core Animation displays the probe
/// inside the commit (after AppKit's layout and display of the window, before the commit's pre-commit handlers, where
/// Chromium's `CATransactionCoordinator` holds a commit), and `step_ca_commit` when the first main run-loop block after
/// the commit runs (an upper bound of the commit's end, before the run's timers and sources). Armed only while someone
/// streams the log.
@MainActor
enum ResizeCommitMarks {
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "live-resize")
    /// The steps armed since the probe last displayed: one, unless a step was cut before its transaction committed
    /// (then they share the commit).
    private static var armed: [(kind: String, step: UInt64, start: UInt64)] = []
    /// The content layer of the last step's window: a divider step (a display-link frame) may begin with no event.
    private static weak var host: CALayer?
    private static let probe = CommitProbe { displayed, ended in committed(displayed: displayed, ended: ended) }

    /// Times the commit of the transaction open now for the step `step` (begun at `start`, uptime ns), in the window of
    /// the event being handled, else the last step's window. No window, no marks.
    static func arm(kind: String, step: UInt64, start: UInt64) {
        if let layer = (NSApp.currentEvent?.window ?? NSApp.keyWindow)?.contentView?.layer { host = layer }
        guard let host else { return }
        armed.append((kind, step, start))
        probe.mark(in: host)
    }

    private static func committed(displayed: CFTimeInterval, ended: CFTimeInterval) {
        let steps = armed
        armed.removeAll()
        for open in steps {
            line(open.kind, open.step, "step_ca_display", displayed, open.start)
            line(open.kind, open.step, "step_ca_commit", ended, open.start)
        }
    }

    /// `at` is `CACurrentMediaTime()` seconds, `start` the same clock in ns (`DispatchTime` uptime).
    private static func line(_ kind: String, _ step: UInt64, _ phase: String, _ at: CFTimeInterval, _ start: UInt64) {
        let ms = (at * 1e9 - Double(start)) / 1e6
        logger.debug("\(kind, privacy: .public) step=\(step, privacy: .public) \(phase, privacy: .public) ms=\(ms, format: .fixed(precision: 3), privacy: .public)")
    }
}
