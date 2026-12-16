import CmuxNextWakeups
import Foundation

/// Drain in-flight writes before a handoff so a send cannot be cut. Hold new
/// requests until refusal, reconnect, close, or the accepted handoff deadline.
/// While waiting for quiet, periodically reopen admission. A terminal start
/// can take minutes and must not freeze unrelated writes for that long.
extension DaemonConnection {
    func serves(_ owner: DaemonIdentity) -> Bool {
        guard let current = ready?.identity else { return false }
        return current.session == owner.session && current.pid == owner.pid && current.generation == owner.generation
    }

    /// The handoff's own requests pass the hold.
    @TaskLocal static var passesHandoffHold = false
    /// Allow the launcher's 60 s exit wait plus a request deadline.
    static let handoffHoldLimit: Duration = .seconds(65)
    /// The longest a new request waits while the handoff waits for the ones in flight to end.
    static let handoffQuietHoldLimit: Duration = .seconds(5)

    /// Runs `handoff` (true: the daemon accepted it and will exit) with no request in flight.
    public func quietHandoff(_ handoff: @Sendable () async -> Bool) async -> Bool {
        await quietHandoff(handoff, accepted: { $0 })
    }

    /// `quietHandoff` for a handoff whose result says whether the daemon accepted it.
    public func quietHandoff<Result: Sendable>(_ handoff: @Sendable () async -> Result,
                                               accepted: (Result) -> Bool) async -> Result {
        while handoffHold != nil { await withCheckedContinuation { handoffQueue.append($0) } }
        handoffHold = [:]
        await waitForQuiet()
        let startSerial = serial
        // concurrency-allow: async binding on the connection actor, always inside a Swift task (no fallback storage, cx-bpcj)
        let result = await Self.$passesHandoffHold.withValue(true) { await handoff() }
        if !accepted(result) || (isReady && serial != startSerial) {
            releaseHandoffHold()
        } else if handoffHold != nil {
            let timer = DemandTimer(owner: "DaemonConnection.handoffHold", clock: clock)
            handoffHoldTimer = timer
            timer.schedule(after: Self.handoffHoldLimit) { [weak self] in await self?.releaseHandoffHold() }
        }
        return result
    }

    /// Close admission again once the last pending request finishes.
    private func waitForQuiet() async {
        while inFlight > 0, handoffHold != nil {
            handoffHoldOpen = false
            let timer = DemandTimer(owner: "DaemonConnection.handoffQuiet", clock: clock)
            handoffHoldTimer = timer
            timer.schedule(after: Self.handoffQuietHoldLimit) { [weak self] in await self?.openHandoffHold() }
            await withCheckedContinuation { quietWaiters.append($0) }
            timer.cancel()
            if handoffHoldTimer === timer { handoffHoldTimer = nil }
        }
        handoffHoldOpen = false
    }

    /// Let requests through until quiet without admitting another handoff.
    func openHandoffHold() {
        guard let held = handoffHold else { return }
        handoffHoldOpen = true
        handoffHold = [:]
        held.values.forEach { $0.resume() }
    }

    /// A request waits here while a quiet handoff runs (or until its task is cancelled).
    func waitOutHandoff() async {
        while handoffHold != nil, !handoffHoldOpen, !Self.passesHandoffHold, !Task.isCancelled {
            handoffHoldNext += 1
            let key = handoffHoldNext
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if handoffHold == nil || handoffHoldOpen { continuation.resume() } else { handoffHold?[key] = continuation }
                }
            } onCancel: {
                // task-owner: one hop back to the actor to resume this cancelled request's continuation
                Task { await self.leaveHandoffHold(key) }
            }
        }
    }

    private func leaveHandoffHold(_ key: UInt64) {
        handoffHold?.removeValue(forKey: key)?.resume()
    }

    func requestStarted() { inFlight += 1 }

    func requestEnded() {
        inFlight -= 1
        guard inFlight == 0, !quietWaiters.isEmpty else { return }
        let waiters = quietWaiters
        quietWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    /// Lets the held requests go (a new connection is ready, the connection closed, the handoff
    /// was refused, or the hold limit passed), then the next queued handoff.
    func releaseHandoffHold() {
        guard let held = handoffHold else { return }
        handoffHold = nil
        handoffHoldOpen = false
        handoffHoldTimer?.cancel()
        handoffHoldTimer = nil
        held.values.forEach { $0.resume() }
        let queued = handoffQueue
        handoffQueue.removeAll()
        queued.forEach { $0.resume() }
    }
}
