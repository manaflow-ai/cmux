public import CmuxNextCompat

/// The main-thread scheduler's runner of ``ObservationStream`` evaluations (plans/cmux-next/main-thread-scheduling.md,
/// G1): each evaluation is one ``MainWorkClass/visible`` task of ``MainFrameBudget``, owned by its stream's site
/// (`#fileID:#line`). The budget's board names it while it runs (the stall watchdog's records), its time is charged to
/// the frame, so the budgeted work after a long evaluation yields to the next frame, and one that runs past the visible
/// share is reported as over budget. During an active motion quiet window (``MainFrameBudget/isMotionHeld``),
/// re-evaluations suspend until the hold ends so multiple invalidations coalesce into one run; outside a hold,
/// evaluations run immediately with no added delay. Installed by ``MainWorkScheduler/runsObservationEvaluations()``.
@MainActor
final class ObservationEvaluationBudget: ObservationEvaluationRunner {
    /// Held weakly so installing ``MainFrameBudget/live`` never retains a transient test budget past its owner.
    weak var budget: MainFrameBudget?
    /// Each site's owner, interned on the board at the site's first evaluation (one lock and one string per site,
    /// about 400 sites in the app; the stream is a plain value with no scheduler at hand where it is made): later
    /// evaluations take one dictionary lookup, no lock and no string.
    private var owners: [ObservationSite: MainTaskOwner] = [:]

    init(budget: MainFrameBudget) {
        self.budget = budget
    }

    func evaluate<T>(at site: ObservationSite, _ body: () -> T) -> T {
        guard let budget else { return body() }
        return budget.runArrived(.visible, owner: owner(of: site, in: budget), body)
    }

    func waitUntilMayEvaluate(at site: ObservationSite) async {
        while !Task.isCancelled, let wait = prepareMotionHoldWait() {
            let gate = wait.gate
            let cancel = wait.cancel
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    gate.install(continuation)
                }
            } onCancel: {
                cancel()
            }
        }
    }

    /// Reads `self.budget`, registers the waiter owning the sole strong `WaitLease`, and produces a
    /// `[weak budget]` cancellation closure synchronously so neither `budget` nor `lease` lives in
    /// `waitUntilMayEvaluate`'s suspended coroutine frame across `await`.
    @inline(never)
    private func prepareMotionHoldWait() -> (gate: WaitGate, cancel: @Sendable () -> Void)? {
        guard let budget, budget.isMotionHeld else { return nil }
        let gate = WaitGate()
        let lease = WaitLease(gate: gate)
        guard let waiterID = budget.whenMotionHoldEnds({ lease.gate.resume() }) else { return nil }
        let cancel: @Sendable () -> Void = { [weak budget] in
            gate.resume()
            MainDelivery().run { [weak budget] in
                budget?.cancelMotionHoldWaiter(waiterID)
            }
        }
        return (gate, cancel)
    }

    private func owner(of site: ObservationSite, in budget: MainFrameBudget) -> MainTaskOwner {
        if let owner = owners[site] { return owner }
        let owner = budget.board.owner(site.name)
        owners[site] = owner
        return owner
    }

    /// One-shot handoff resuming a suspended observation re-evaluation at most once.
    private nonisolated final class WaitGate: Sendable {
        private struct State {
            var continuation: CheckedContinuation<Void, Never>?
            var finished = false
        }

        private let state = Mutex(State())

        func install(_ continuation: CheckedContinuation<Void, Never>) {
            let resumeNow = state.withLock { s -> Bool in
                if s.finished { return true }
                s.continuation = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }

        func resume() {
            let continuation = state.withLock { s -> CheckedContinuation<Void, Never>? in
                s.finished = true
                defer { s.continuation = nil }
                return s.continuation
            }
            continuation?.resume()
        }

        nonisolated deinit {
            resume()
        }
    }

    /// Held only by the budget's waiter closure so releasing the budget mid-hold still resumes the continuation.
    private nonisolated final class WaitLease: Sendable {
        let gate: WaitGate

        init(gate: WaitGate) {
            self.gate = gate
        }

        nonisolated deinit {
            gate.resume()
        }
    }
}
