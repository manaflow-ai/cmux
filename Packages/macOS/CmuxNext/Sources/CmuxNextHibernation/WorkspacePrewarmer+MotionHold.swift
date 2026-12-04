import CmuxNextWakeups
import Foundation

extension WorkspacePrewarmer {
    /// Pending speculative warm-up work held until the active motion quiet window ends.
    struct MotionDeferral {
        weak var explicitBudget: MainFrameBudget?
        weak var watchedBudget: MainFrameBudget?
        var waiterID: UUID?
        var pendingShownID: (generation: UInt64, id: String)?
        var steps: [(generation: UInt64, work: @MainActor () -> Void)] = []
    }

    /// Returns the budget holding a motion quiet window, if any (`explicitBudget` first, then `MainFrameBudget.live`).
    private var holdingBudget: MainFrameBudget? {
        if let explicit = motionDeferral.explicitBudget, explicit.isMotionHeld { return explicit }
        if let live = MainFrameBudget.live, live.isMotionHeld { return live }
        return nil
    }

    /// Defers `shownRested(_:)` (`stepAhead` and neighbor attaches) while a motion quiet window is active,
    /// coalescing repeated rests into the latest shown workspace.
    func deferShownRestedIfHeld(_ id: String) -> Bool {
        guard let budget = holdingBudget else { return false }
        motionDeferral.pendingShownID = (generation, id)
        armMotionWaiter(on: budget)
        return true
    }

    /// Builds workspace `id`'s view in one idle frame step, then warms its shown tabs one step each. Each step checks
    /// again that it is still wanted (the budget, the shown and parked workspaces may have changed meanwhile) and
    /// yields while a motion quiet window is active.
    func mount(_ id: String) {
        let queued = generation
        enqueueWhenQuiet(generation: queued) { [weak self] in
            guard let self, generation == queued else { return }
            let budget = accuracy.applied(to: self.budget)
            guard budget.mounts > 0, id != hooks.shown(), hooks.parked(id) == nil, views[id] == nil, let view = hooks.build(id) else { return }
            views[id] = view
            for gone in mounted.add(id, at: .now, capacity: budget.mounts) { drop(gone) }
            armGrace()
            warm(view, budget: budget)
        }
    }

    /// Enqueues content-ahead warm steps for `view`, deferring step generation and execution during motion holds.
    func warm(_ view: View, budget: WorkspacePrewarmBudget) {
        let queued = generation
        if let holding = holdingBudget {
            motionDeferral.steps.append((queued, { [weak self, weak view] in
                guard let self, generation == queued, let view, hooks.isWaiting(view) else { return }
                warm(view, budget: accuracy.applied(to: self.budget))
            }))
            armMotionWaiter(on: holding)
            return
        }
        for step in hooks.warmSteps(view, budget.contents) {
            enqueueWhenQuiet(generation: queued) { [weak self, weak view] in
                guard let self, generation == queued, let view, hooks.isWaiting(view) else { return } // shown meanwhile: its own show makes it
                step()
            }
        }
    }

    /// Enqueues `work` when no motion hold is active; if a hold is active now or begins before `enqueue` runs `work`,
    /// parks `work` until the hold ends so speculative work never builds views inside a split/close/zoom frame.
    func enqueueWhenQuiet(generation queued: UInt64, _ work: @escaping @MainActor () -> Void) {
        if let budget = holdingBudget {
            motionDeferral.steps.append((queued, work))
            armMotionWaiter(on: budget)
            return
        }
        enqueue { [weak self] in
            guard let self, generation == queued else { return }
            if let budget = holdingBudget {
                motionDeferral.steps.append((queued, work))
                armMotionWaiter(on: budget)
                return
            }
            work()
        }
    }

    /// Drops any deferred motion-hold work and cancels the pending wake waiter (`dropAll()`).
    func cancelMotionDeferral() {
        cancelMotionWaiter()
        motionDeferral.pendingShownID = nil
        motionDeferral.steps.removeAll(keepingCapacity: false)
    }

    private func armMotionWaiter(on budget: MainFrameBudget) {
        if motionDeferral.waiterID != nil, motionDeferral.watchedBudget === budget { return }
        cancelMotionWaiter()
        if let id = budget.whenMotionHoldEnds({ [weak self] in self?.flushMotionDeferred() }) {
            motionDeferral.watchedBudget = budget
            motionDeferral.waiterID = id
        }
    }

    private func cancelMotionWaiter() {
        if let id = motionDeferral.waiterID {
            motionDeferral.watchedBudget?.cancelMotionHoldWaiter(id)
        }
        motionDeferral.waiterID = nil
        motionDeferral.watchedBudget = nil
    }

    private func flushMotionDeferred() {
        motionDeferral.waiterID = nil
        motionDeferral.watchedBudget = nil
        if let budget = holdingBudget {
            armMotionWaiter(on: budget)
            return
        }
        let shown = motionDeferral.pendingShownID
        motionDeferral.pendingShownID = nil
        let steps = motionDeferral.steps
        motionDeferral.steps.removeAll(keepingCapacity: true)
        if let shown, shown.generation == generation {
            shownRested(shown.id)
        }
        for item in steps where item.generation == generation {
            enqueueWhenQuiet(generation: item.generation, item.work)
        }
    }
}
