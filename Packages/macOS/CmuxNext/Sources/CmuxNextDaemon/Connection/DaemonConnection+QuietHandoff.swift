import CmuxNextWakeups
import Foundation

/// A handoff of this connection's daemon that cuts no request (hq-6d 2026-10-14: a cut Home send is
/// the "Not Delivered" class). `quietHandoff` holds every new `request` and `resourceRequest`, waits
/// until none of this connection is in flight, then runs the handoff. When the daemon accepts it,
/// the held requests go to the next daemon once the connection is ready again; they go on anyway
/// (and fail as before) when the connection closes for good or after `handoffHoldLimit`. When it
/// refuses, they go on at once. One handoff at a time: a second waits until the first's hold ends.
///
/// The wait for quiet holds new requests for at most `handoffQuietHoldLimit`. A request already in
/// flight can take minutes (a terminal start has no deadline, an app run waits on its relay): held
/// behind it, every write of the app waited too. On 2026-12-06 a nightly's handoff held the
/// Settings page's writes, Home sends and tab creates for 14 minutes, so no setting changed from
/// Settings while `cmux settings set` (its own connection) still did. Past the limit the held
/// requests go on to the running daemon, and the hold is taken again the next time none is in flight.
extension DaemonConnection {
    /// The handoff's own requests pass the hold.
    @TaskLocal static var passesHandoffHold = false
    /// The longest a request waits for the next daemon: the launcher's 60 s wait for the old
    /// daemon to exit, plus a request deadline.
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

    /// Returns once no request is in flight, with new ones held. While earlier requests still run,
    /// new ones are held at most `handoffQuietHoldLimit`: then they go on (``openHandoffHold()``)
    /// and the hold closes again when the connection next has none in flight.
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

    /// The wait for quiet outlasted `handoffQuietHoldLimit`: the held requests and new ones go on
    /// to the running daemon until the handoff's next try (the hold stays, so no other handoff starts).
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
