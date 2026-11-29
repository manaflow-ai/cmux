import Foundation
import QuartzCore
import os

/// A resize step's own Core Animation transaction, timed where it commits: the live-resize log's `step_ca_precommit`
/// and `step_ca_commit` lines, in ms since the step began (``ResizeStepLog``).
///
/// From macOS 26 AppKit's update cycle flushes the main thread's transaction from an entry observer of the event
/// loop's next run, before that run's timers and sources (the CEF pump among them). The step log's `step_precommit`
/// and `step_commit` are beforeWaiting observers, so they come after that work. The pre-commit handler here is added
/// at the step's start, before `setFrame`, so it runs ahead of any pre-commit handler added inside it (Chromium's
/// `CATransactionCoordinator`, a Views window bridge's resize sync). The post-commit handler runs once the commit is
/// done. Armed only while someone streams the log.
nonisolated enum ResizeCommitMarks {
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "live-resize")

    /// Adds both handlers to the current transaction, the one this step's frame commits in.
    static func arm(kind: String, step: UInt64, start: UInt64) {
        CATransaction.addCommitHandler({ line(kind, step, "step_ca_precommit", start) }, forPhase: .preCommit)
        CATransaction.addCommitHandler({ line(kind, step, "step_ca_commit", start) }, forPhase: .postCommit)
    }

    private static func line(_ kind: String, _ step: UInt64, _ phase: String, _ start: UInt64) {
        let ms = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000
        logger.debug("\(kind, privacy: .public) step=\(step, privacy: .public) \(phase, privacy: .public) ms=\(ms, format: .fixed(precision: 3), privacy: .public)")
    }
}
