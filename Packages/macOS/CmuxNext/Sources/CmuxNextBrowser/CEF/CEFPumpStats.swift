import Foundation

/// Counters of the external message pump since `CefInitialize` (`debug.cef`
/// `pump`). Wakeups per second over an interval is the difference of
/// `workRuns` between two reads divided by the interval.
public nonisolated struct CEFPumpStats: Equatable, Sendable {
    /// `CefDoMessageLoopWork` calls.
    public var workRuns = 0
    /// `OnScheduleMessagePumpWork(0)` requests (and cmux's own "pump now").
    public var immediateRequests = 0
    /// `OnScheduleMessagePumpWork(delay > 0)` requests.
    public var delayedRequests = 0
    /// Timer fires that arrived while `CefDoMessageLoopWork` was already
    /// running (a nested run loop) and were deferred.
    public var reentrantFires = 0
    /// `CefDoMessageLoopWork` calls that used CEF's whole 10 ms time slice,
    /// so work may remain that CEF does not schedule again.
    public var longWorkRuns = 0
    /// Total time inside `CefDoMessageLoopWork`, in seconds.
    public var workSeconds: Double = 0
    /// Timer fires that were follow-up wakes after a pass (the safety net
    /// for delayed work CEF does not report), not CEF requests.
    public var followUpRuns = 0
    /// The gap of the pending follow-up wake in seconds, 0 when none is
    /// pending (the pump then sleeps until CEF asks).
    public var fallbackInterval: Double = 0
    /// Delayed requests from Chromium threads kept with no main wake, because the armed fire came
    /// first (``CEFPumpCrossThreadGate``); the main thread merges them at its next pass or re-arm.
    /// They are not in ``delayedRequests``.
    public var keptCrossThreadRequests = 0
    /// Lever 4e (``CEFMessagePump/runIfDueAtStep()``): passes run at a resize step's start, steps with no due work, and
    /// steps that began inside a pass (skipped).
    public var stepRuns = 0
    public var stepNotDue = 0
    public var stepSkippedInPass = 0
    /// Lever 4e's steps-only form (`CMUX_NEXT_CEF_PUMP_AT_STEP=steps`): timer passes held for a resize step's start, the
    /// ms they waited in all, those that ran at the bound because no step came, and those the resize's end ran.
    public var stepDeferred = 0
    public var stepDeferredMs = 0.0
    public var stepDeferTimeouts = 0
    public var stepDeferFlushes = 0
    /// Page-sync arm A (``CEFMessagePump/runIfDueAtStepEnd()``): passes run at the end of a window step's layout, steps
    /// whose end had no due work, and ends reached inside a pass (skipped).
    public var stepEndRuns = 0
    public var stepEndNotDue = 0
    public var stepEndSkippedInPass = 0

    public init() {}

    /// The counters `debug.cef` reports as `pump`, by key (milliseconds for the times), as
    /// ``CEFTrackerStats/reportFields`` does for the tracker: the mapping belongs with the counters,
    /// not in the app's `debug.cef` handler. Pump wakeups per second = the change of `work_runs`
    /// over an interval.
    public var reportFields: [String: Double] {
        ["work_runs": Double(workRuns), "immediate_requests": Double(immediateRequests),
         "delayed_requests": Double(delayedRequests), "reentrant_fires": Double(reentrantFires),
         "long_work_runs": Double(longWorkRuns), "follow_up_runs": Double(followUpRuns),
         "kept_cross_thread_requests": Double(keptCrossThreadRequests),
         "step_runs": Double(stepRuns), "step_not_due": Double(stepNotDue),
         "step_skipped_in_pass": Double(stepSkippedInPass),
         "step_deferred": Double(stepDeferred), "step_deferred_ms": stepDeferredMs,
         "step_defer_timeouts": Double(stepDeferTimeouts), "step_defer_flushes": Double(stepDeferFlushes),
         "step_end_runs": Double(stepEndRuns), "step_end_not_due": Double(stepEndNotDue),
         "step_end_skipped_in_pass": Double(stepEndSkippedInPass),
         "work_ms": workSeconds * 1_000, "fallback_ms": fallbackInterval * 1_000]
    }
}
