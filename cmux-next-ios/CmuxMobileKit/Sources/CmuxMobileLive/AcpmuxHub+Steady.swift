import CmuxConnectivityTelemetry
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
/// Now a request waits, bounded, for a channel that is coming back, and an idempotent read whose
/// channel goes silent for ``stallAfter`` (or closes) has the hub recover the channel once
/// (``onStall``, one recovery shared by every read that stalled) and is asked again on the new one.
/// Mutations and prompts are never sent twice.
///
/// A channel is judged by what it delivers, never by how long one reply takes (2026-12-07). The
/// first version timed each read: unanswered for 6 s, the channel was replaced, however much the
/// Mac was still sending on it. Over cellular, behind a 3,400-row session list and a page of
/// records, a reply took longer than that on a channel that never went quiet; the replacement
/// threw the Mac's work away and asked for it all again on the same slow path, so the phone
/// rebound every 20 to 40 s and nothing loaded while the Mac showed as connected (a user's
/// Wi-Fi-to-cellular log, 2026-12-07; Leo's loaded Mac, 2026-11-27, cmux#66418; Austin's chats
/// stuck on "Connecting to <Mac>…", cmux#74478). A large reply or a slow Mac keeps frames coming
/// or answers the probe; only a channel that sends nothing and answers nothing is dead.
extension AcpmuxHub {
    /// A channel coming back (a redial after the app was in the background, a rebind) is ready
    /// within a few seconds; past this the request says offline.
    nonisolated static let defaultReadyGrace: Duration = .seconds(10)
    /// A read whose channel sends nothing at all for this long (no reply, no notice, no part of
    /// a large message) is asked whether the channel is alive (``answers(_:within:)``). Not a
    /// bound on the read: a read keeps its own deadline while its channel delivers.
    nonisolated static let defaultStallAfter: Duration = .seconds(6)

    /// Reads that change nothing on the Mac: safe to ask again on a fresh channel.
    nonisolated static let steadyMethods: Set<String> = [
        "_acpmux/sessions", "_acpmux/watch", "_acpmux/harnesses", "_acpmux/info",
        "_acpmux/events", "_acpmux/models", "_acpmux/attachment",
    ]

    /// Failures of the channel or link itself (not the Mac's answer): worth a fresh channel.
    nonisolated static func isChannelFailure(_ error: any Error) -> Bool {
        guard let error = error as? LinkError else { return false }
        return ["timeout", "closed", "offline", "reply_timeout", "write_timeout", "eof"].contains(error.code)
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
    /// fails as closed, and it is asked again on the new channel).
    func steady<T: Sendable>(_ method: String, stallWatch: Bool,
                             _ body: @MainActor (AcpmuxConnection) async throws -> T) async throws -> T {
        guard steadyReads else {
            guard let connection else { throw LinkError(code: "offline", message: "Not connected to the Mac") }
            return try await body(connection)
        }
        let first = try await liveConnection()
        guard Self.steadyMethods.contains(method) else { return try await body(first) }
        let heardAtStart = await first.inboundFrames
        let watch: Task<Void, Never>? = stallWatch && onStall != nil ? Task { @MainActor [weak self] in
            guard let self else { return }
            guard await Self.goesQuiet(first, for: self.stallAfter, clock: self.steadyClock) else { return }
            await self.recover(from: first, why: "stalled", method: method)
        } : nil
        defer { watch?.cancel() }
        do {
            return try await body(first)
        } catch where Self.isChannelFailure(error) && !Task.isCancelled {
            // A read that ran out its own deadline while the Mac kept sending on the channel
            // waited on a slow Mac or a slow path, not a dead channel: a fresh channel would only
            // ask everything again on the same path.
            if ["timeout", "reply_timeout"].contains((error as? LinkError)?.code ?? ""),
               connection === first, await first.inboundFrames != heardAtStart {
                log.info("acpmux read \(method, privacy: .public) timed out on a live channel: not recovering")
                throw error
            }
            await recover(from: first, why: (error as? LinkError)?.code ?? "other", method: method)
            // Not replaced (its link is down and comes back on its own, or nothing recovers this
            // hub): asking the same channel again would only wait again.
            if connection === first { throw error }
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
        // A channel that is still open and has not answered ("stalled", "timeout") is asked a
        // cheap read first, whatever is in flight on it: answered (or anything else heard
        // meanwhile), it is alive and only slow, and the read keeps its own deadline; replacing it
        // would cut off the prompts and pages it is still working on and ask for them again on the
        // same path. Unanswered and silent, it is dead, and it is recovered. A closed channel has
        // nothing left to lose.
        if why == "stalled" || why == "timeout", await Self.answers(stale, within: stallAfter) {
            log.info("acpmux read \(method, privacy: .public) slow on a live channel: not recovering")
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

    /// Whether `channel` still answers: a cheap idempotent read (the harness list), bounded, or
    /// anything else the Mac sent on it meanwhile (the probe's own answer may wait behind the
    /// replies queued before it on a loaded Mac or a slow path).
    static func answers(_ channel: AcpmuxConnection, within bound: Duration) async -> Bool {
        let heard = await channel.inboundFrames
        if (try? await channel.request("_acpmux/harnesses", .object([:]), timeout: bound)) != nil { return true }
        return await channel.inboundFrames != heard
    }

    /// Waits until `channel` sends nothing for a whole `quiet` (true: stalled), or the waiting
    /// task is cancelled (false: the read was answered). Each window in which a frame came starts
    /// the wait again, so a read queued behind long pages or the parts of a large reply is never
    /// taken for a dead channel.
    static func goesQuiet(_ channel: AcpmuxConnection, for quiet: Duration, clock: any Clock<Duration>) async -> Bool {
        var heard = await channel.inboundFrames
        while true {
            do { try await clock.sleep(for: quiet) } catch { return false }
            guard !Task.isCancelled else { return false }
            let now = await channel.inboundFrames
            if now == heard { return true }
            heard = now
        }
    }
}
