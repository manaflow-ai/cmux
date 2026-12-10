import CmuxConnectivityTelemetry
import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "acpmux")

/// Requests that ride out a blip instead of showing it (Leo 2026-11-21: "i keep seeing "the mac
/// didnt answer in time" i dont want to see that").
///
/// Before this, every request went to the channel as it was at that moment:
/// - during a reconnect (every foreground after the app was in the background redials) there was
///   no channel, and the request failed at once with "Not connected";
/// - when the `acpmux` channel went quiet while the Mac's link stayed healthy (its heartbeat
///   probes the link, not the channel), each read waited its whole 20 to 30 s deadline and then
///   said the Mac didn't answer. Only the Feed's Retry button opened a fresh channel.
///
/// Now a request waits, bounded, for a channel that is coming back, and an idempotent read that
/// goes unanswered for ``stallAfter`` (or loses its channel) has the hub recover the channel once
/// (``onStall``, one recovery shared by every read that stalled) and is asked again on the new one.
/// Mutations and prompts are never sent twice.
extension AcpmuxHub {
    /// A channel coming back (a redial after the app was in the background, a rebind) is ready
    /// within a few seconds; past this the request says offline.
    nonisolated static let defaultReadyGrace: Duration = .seconds(10)
    /// A read the Mac has not answered in this long counts as stalled. A page is at most a few
    /// hundred rows, answered in well under a second on a healthy channel, even over a relay.
    nonisolated static let defaultStallAfter: Duration = .seconds(6)

    /// Reads that change nothing on the Mac: safe to ask again on a fresh channel.
    nonisolated static let steadyMethods: Set<String> = [
        "_acpmux/sessions", "_acpmux/watch", "_acpmux/harnesses", "_acpmux/info",
        "_acpmux/events", "_acpmux/models", "_acpmux/attachment",
    ]

    /// The Mac's refusals of a channel that a fresh one answers: its credential, which the Mac app
    /// replaced with a newer one (``AgentStartCopy/replacedReason``; the next channel carries the
    /// new one), and its Full access, which the person changed since it connected
    /// (``AgentStartCopy/accessChangedReason``; the next channel is served by the setting now).
    nonisolated static let channelRefusals: Set<String> = [AgentStartCopy.replacedReason, AgentStartCopy.accessChangedReason]

    /// Failures of the channel or link itself (not the Mac's answer): worth a fresh channel. So
    /// are the Mac's ``channelRefusals``.
    nonisolated static func isChannelFailure(_ error: any Error) -> Bool {
        if let refused = error as? AcpmuxConnection.RPCError { return channelRefusals.contains(refused.reason ?? "") }
        guard let error = error as? LinkError else { return false }
        return ["timeout", "closed", "offline", "reply_timeout", "write_timeout", "eof"].contains(error.code)
    }

    /// An older Mac's `device.revoked`: one whose acpmux does not name `device.replaced` among its
    /// reasons (``reasons``, `initialize` `_meta.acpmux.reasons`) said `device.revoked` for a
    /// credential its Mac app replaced too, which a fresh channel answers. Its first one is taken
    /// for a refused channel (a read is asked again, a prompt held, on a fresh channel); refused
    /// again there, or the fresh channel refused, it is the removal. A Mac that names its reasons
    /// says `device.revoked` only for a phone the person removed: the removal at once.
    func mayBeRefusedChannel(_ error: any Error) -> Bool {
        (error as? AcpmuxConnection.RPCError)?.reason == AgentStartCopy.removedReason
            && !reasons.contains(AgentStartCopy.replacedReason)
    }

    /// After a prompt's failure: a channel the Mac refused (``channelRefusals``, or an older Mac's
    /// first `device.revoked`: ``mayBeRefusedChannel(_:)``), which may stay open until the Mac
    /// closes it, is replaced now, so the prompt held for the next channel goes.
    func recoverRefused(_ channel: AcpmuxConnection, _ error: any Error) async {
        guard let refused = error as? AcpmuxConnection.RPCError,
              Self.isChannelFailure(refused) || mayBeRefusedChannel(refused) else { return }
        await recover(from: channel, why: refused.reason ?? "refused", method: "session/prompt")
    }

    /// The current channel, or the next one if it is coming back (bounded by ``readyGrace``).
    func liveConnection() async throws -> AcpmuxConnection {
        if let connection { return connection }
        return try await readyConnection()
    }

    /// The current channel once it is ready, waiting for it at most ``readyGrace``.
    func readyConnection() async throws -> AcpmuxConnection {
        if isReady, let connection { return connection }
        if steadyReads {
            let ready = await waitUntilReady(timeout: readyGrace, clock: steadyClock)
            try Task.checkCancellation()
            if ready, let connection { return connection }
        }
        throw LinkError(code: "offline", message: "Not connected to the Mac")
    }

    /// `body` on the current channel; for a read in ``steadyMethods``, recovered and retried once.
    /// `stallWatch`: a read unanswered past ``stallAfter`` recovers the channel (its own reply then
    /// fails as closed, and it is asked again on the new channel). An older Mac's `device.revoked`
    /// is retried so once too (``mayBeRefusedChannel(_:)``); its second is the read's answer.
    func steady<T: Sendable>(_ method: String, stallWatch: Bool,
                             _ body: @MainActor (AcpmuxConnection) async throws -> T) async throws -> T {
        guard steadyReads else {
            guard let connection else { throw LinkError(code: "offline", message: "Not connected to the Mac") }
            return try await body(connection)
        }
        let first = try await liveConnection()
        guard Self.steadyMethods.contains(method) else { return try await body(first) }
        let watch: Task<Void, Never>? = stallWatch && onStall != nil ? Task { @MainActor [weak self] in
            guard let self else { return }
            try? await self.steadyClock.sleep(for: self.stallAfter)
            guard !Task.isCancelled else { return }
            await self.recover(from: first, why: "stalled", method: method)
        } : nil
        defer { watch?.cancel() }
        do {
            return try await body(first)
        } catch where (Self.isChannelFailure(error) || mayBeRefusedChannel(error)) && !Task.isCancelled {
            let why = (error as? LinkError)?.code ?? (error as? AcpmuxConnection.RPCError)?.reason ?? "other"
            await recover(from: first, why: why, method: method)
            // Not replaced (its link is down and comes back on its own, or nothing recovers this
            // hub): asking the same channel again would only wait again.
            if connection === first { throw error }
            // An older Mac refused the fresh channel itself with `device.revoked`: the removal.
            if mayBeRefusedChannel(error), let refused = refusedBind, refused.reason == AgentStartCopy.removedReason {
                throw refused
            }
            let next = try await liveConnection()
            let answer = try await body(next)
            ConnectivityTelemetry.shared.record(.hub, "read_recovered", outcome: .success,
                                                fields: ["method": .text(method)])
            return answer
        }
    }

    /// Recovers the channel `stale` once: every read that stalled on it waits on the same
    /// recovery. A channel already replaced needs none.
    func recover(from stale: AcpmuxConnection, why: String, method: String) async {
        if let recovering {
            await recovering.value
            return
        }
        // The stalled channel is still bound, or it closed under a link that may still be up
        // (nothing else rebinds then; a link that is down makes `onStall` a no-op and its own
        // reconnect binds the next channel).
        guard connection === stale || connection == nil, let onStall else { return }
        // A read that is only slow behind a prompt or mutation on a healthy channel is left to its
        // own deadline: replacing the channel would cut that work off. The channel is asked a
        // cheap read first: answered, it is alive (busy, not stalled); unanswered, it is dead and
        // its write is lost with it, so it is recovered. A closed channel has nothing left to lose.
        // "stalled" and "timeout" are both a channel that is still open and has not answered.
        if why == "stalled" || why == "timeout", await stale.hasWritesInFlight, await Self.answers(stale, within: stallAfter) {
            log.info("acpmux read \(method, privacy: .public) slow behind a write on a live channel: not recovering")
            return
        }
        // Asked again: another read may have started a recovery while this one waited above.
        if let recovering {
            await recovering.value
            return
        }
        log.info("acpmux channel \(why, privacy: .public) on \(method, privacy: .public): recovering")
        ConnectivityTelemetry.shared.record(.hub, "channel_recover", outcome: .failure,
                                            fields: ["why": .text(why), "method": .text(method)])
        let task = Task { @MainActor in await onStall() }
        recovering = task
        await task.value
        if recovering == task { recovering = nil }
    }

    /// Whether `channel` still answers: a cheap idempotent read (the harness list), bounded.
    static func answers(_ channel: AcpmuxConnection, within bound: Duration) async -> Bool {
        (try? await channel.request("_acpmux/harnesses", .object([:]), timeout: bound)) != nil
    }
}
