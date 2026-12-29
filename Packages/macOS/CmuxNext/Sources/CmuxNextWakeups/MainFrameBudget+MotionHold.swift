public import CmuxNextCompat
public import Foundation

extension MainFrameBudget {
    /// Maximum single-shot safety timer sleep (1 hour) so huge caps never overflow wall-clock deadlines.
    private static let maxExpiryTimerDelayNanos: UInt64 = 3_600_000_000_000

    struct MotionHoldEntry {
        let id: UUID
        let reason: String
        let expiresAt: UInt64
    }

    struct MotionHoldState {
        var entries: [MotionHoldEntry] = []
        var waiters: [UUID: @MainActor () -> Void] = [:]
        var waiterOrder: [UUID] = []
        var onEnded: (@MainActor () -> Void)?
        var onSchedulerWake: (@MainActor () -> Void)?
        var expiryTimer: DemandTimer?
        var armedDeadline: UInt64?
        /// Since when `.automation` has waited for `scheduledLimitNanos > 0` after an over-budget render pass.
        var automationRenderWaitStart: UInt64?
        var automationRenderAsked = false
    }

    /// The process's live budget, backed by the existing ``ObservationSite/evaluations`` runner slot
    /// installed by ``MainWorkScheduler/app(budget:)`` / ``MainWorkScheduler/runsObservationEvaluations()``.
    /// Setting this installs (holding the budget weakly) or clears that runner.
    public static var live: MainFrameBudget? {
        get { (ObservationSite.evaluations as? ObservationEvaluationBudget)?.budget }
        set { ObservationSite.evaluations = newValue.map(ObservationEvaluationBudget.init(budget:)) }
    }

    /// Acquires a motion quiet window hold on ``live`` (returns `nil` when no live budget is installed).
    public static func beginLiveMotionHold(reason: String, maxDurationNanos: UInt64 = 1_500_000_000) -> UUID? {
        live?.beginMotionHold(reason: reason, maxDurationNanos: maxDurationNanos)
    }

    /// Releases a motion quiet window hold previously acquired on ``live`` (`nil` or unknown tokens are no-ops).
    public static func endLiveMotionHold(_ id: UUID?) {
        guard let id else { return }
        live?.endMotionHold(id)
    }

    /// Whether at least one unexpired motion hold is active. Prunes any expired tokens using this budget's
    /// clock first, firing end notifications if the last active token expired.
    public var isMotionHeld: Bool {
        guard !motionHold.entries.isEmpty else { return false }
        return pruneMotionHolds(at: uptimeNanos())
    }

    /// Number of currently active (unexpired) motion holds, after pruning expired tokens.
    public var motionHoldCount: Int {
        _ = isMotionHeld
        return motionHold.entries.count
    }

    /// Reasons of currently active (unexpired) motion holds in acquisition order, after pruning expired tokens.
    public var motionHoldReasons: [String] {
        _ = isMotionHeld
        return motionHold.entries.map(\.reason)
    }

    /// Persistent wake callback invoked whenever active motion holds drop from non-empty to empty
    /// (via ``endMotionHold(_:)`` or safety expiry).
    public var onMotionHoldEnded: (@MainActor () -> Void)? {
        get { motionHold.onEnded }
        set { motionHold.onEnded = newValue }
    }

    /// Begins a reference-counted motion quiet window. While any unexpired hold is active, ``mayRun(_:)``
    /// returns `false` for `.visible`, `.automation`, and `.background` (letting only unbudgeted `.input`
    /// and `.frame` work run). A dropped token expires automatically after `maxDurationNanos` on this
    /// budget's clock so the queue can never starve permanently.
    public func beginMotionHold(reason: String, maxDurationNanos: UInt64 = 1_500_000_000) -> UUID {
        let id = UUID()
        if !motionHold.entries.isEmpty { _ = pruneMotionHolds(at: uptimeNanos()) }
        guard maxDurationNanos > 0 else { return id }
        let now = uptimeNanos()
        let (sum, overflow) = now.addingReportingOverflow(maxDurationNanos)
        motionHold.entries.append(MotionHoldEntry(id: id, reason: reason, expiresAt: overflow ? .max : sum))
        armMotionHoldExpiry(now: now)
        return id
    }

    /// Ends the motion hold token returned by ``beginMotionHold(reason:maxDurationNanos:)``.
    /// Duplicate, unknown, or already-expired tokens are safe no-ops. When the last active hold ends,
    /// invokes ``onMotionHoldEnded`` and drains any registered one-shot waiters.
    public func endMotionHold(_ id: UUID) {
        guard !motionHold.entries.isEmpty else { return }
        let now = uptimeNanos()
        motionHold.entries.removeAll { $0.id == id || $0.expiresAt <= now }
        if motionHold.entries.isEmpty {
            drainMotionHoldEnded()
        } else {
            armMotionHoldExpiry(now: now)
        }
    }

    /// Runs `body` immediately and returns `nil` when no motion hold is active; otherwise registers a
    /// one-shot FIFO waiter invoked once the last active motion hold ends or expires, returning a token
    /// that can be passed to ``cancelMotionHoldWaiter(_:)``.
    @discardableResult
    public func whenMotionHoldEnds(_ body: @escaping @MainActor () -> Void) -> UUID? {
        guard isMotionHeld else {
            body()
            return nil
        }
        let id = UUID()
        motionHold.waiters[id] = body
        motionHold.waiterOrder.append(id)
        return id
    }

    /// Cancels a pending one-shot waiter registered with ``whenMotionHoldEnds(_:)`` if it has not yet run.
    public func cancelMotionHoldWaiter(_ id: UUID) {
        guard motionHold.waiters.removeValue(forKey: id) != nil else { return }
        motionHold.waiterOrder.removeAll { $0 == id }
    }

    /// Removes expired motion holds at `now` and fires end callbacks if the last active hold expired.
    /// Returns `true` when at least one hold remains active.
    func pruneMotionHolds(at now: UInt64) -> Bool {
        guard !motionHold.entries.isEmpty else { return false }
        if motionHold.entries.contains(where: { $0.expiresAt <= now }) {
            motionHold.entries.removeAll { $0.expiresAt <= now }
            if motionHold.entries.isEmpty {
                drainMotionHoldEnded()
                return !motionHold.entries.isEmpty
            }
            armMotionHoldExpiry(now: now)
        }
        return true
    }

    /// Whether `.automation` may start when the prior render pass already consumed ``Budgets/passTarget``
    /// (`limit == 0`). Defers until a lighter render pass arrives or ``Budgets/idleTimeout`` elapses,
    /// allowing at most one anti-starvation task per exhausted frame.
    func hasAutomationRenderRoom(_ now: UInt64, limit: UInt64, ran: Bool) -> Bool {
        if limit > 0 {
            motionHold.automationRenderWaitStart = nil
            return true
        }
        motionHold.automationRenderAsked = true
        if ran { return false }
        guard let since = motionHold.automationRenderWaitStart else {
            motionHold.automationRenderWaitStart = now
            return false
        }
        return now &- since >= idleTimeoutNanos
    }

    func resetAutomationRenderWaitOnRoll() {
        if !motionHold.automationRenderAsked { motionHold.automationRenderWaitStart = nil }
        motionHold.automationRenderAsked = false
    }

    /// True while an open task admitted as the frame's first `.automation` task has not yet launched
    /// a nested `.automation` child (so `FrameBatchQueue` wrapping `MainActorWorkQueue.drainFrame`
    /// pops its first anti-starvation request instead of exiting immediately with zero items run).
    var hasUnconsumedFirstAutomation: Bool {
        open.contains { $0.wasFirstAutomationInFrame && !$0.hadAutomationChild }
    }

    /// Marks open first-of-frame `.automation` tasks as having run a nested `.automation` child and
    /// clears the render-exhaustion wait start.
    func markAutomationChildStarted() {
        for index in open.indices where open[index].wasFirstAutomationInFrame {
            open[index].hadAutomationChild = true
        }
        motionHold.automationRenderWaitStart = nil
    }

    private func drainMotionHoldEnded() {
        motionHold.expiryTimer?.cancel()
        motionHold.armedDeadline = nil
        let order = motionHold.waiterOrder
        let waiters = motionHold.waiters
        motionHold.waiterOrder.removeAll(keepingCapacity: true)
        motionHold.waiters.removeAll(keepingCapacity: true)
        let onEnded = motionHold.onEnded
        let onSchedulerWake = motionHold.onSchedulerWake
        onEnded?()
        for id in order {
            waiters[id]?()
        }
        onSchedulerWake?()
    }

    private func armMotionHoldExpiry(now: UInt64) {
        guard let latest = motionHold.entries.map(\.expiresAt).max(), latest > now else { return }
        if motionHold.armedDeadline == latest, motionHold.expiryTimer?.isScheduled == true { return }
        let timer = motionHold.expiryTimer ?? DemandTimer(owner: "MainFrameBudget.motionHold")
        motionHold.expiryTimer = timer
        motionHold.armedDeadline = latest
        let armedAt = now
        let delayNanos = min(latest - now, Self.maxExpiryTimerDelayNanos)
        let delay = Duration.seconds(Int64(clamping: delayNanos / 1_000_000_000))
            + Duration.nanoseconds(Int64(clamping: delayNanos % 1_000_000_000))
        timer.schedule(after: delay, reason: "motion-hold-expiry") { @MainActor [weak self] in
            self?.motionHoldTimerFired(armedAt: armedAt)
        }
    }

    private func motionHoldTimerFired(armedAt: UInt64) {
        motionHold.armedDeadline = nil
        guard !motionHold.entries.isEmpty else { return }
        let now = uptimeNanos()
        // Only re-arm when the clock actually advanced (a frozen test clock drives expiry explicitly).
        if pruneMotionHolds(at: now) {
            let after = uptimeNanos()
            if after > armedAt { armMotionHoldExpiry(now: after) }
        }
    }
}
