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
    /// a large message) is asked whether the channel is alive (``answers(_:within:)``), and the
    /// probe gets as long again. Not a bound on the read: a read keeps its own deadline while its
    /// channel delivers or answers the probe. 1 s, about ten of a phone's slowest round trips over
    /// the relay (16 Plus over TURN, 2026-12-19: 29 to 100 ms, 95 ms at the 90th percentile):
    /// at 6 s a read lost on a dead channel waited 6 s for the silence and 6 s more for the probe,
    /// and the page above came 13 to 19 s after the ask, the spinner meanwhile (Aziz: "sometimes it
    /// gets stuck and doesn't fetch"). A probe alive but slow is safe to ask often: it is one tiny
    /// read, and a channel that answers it is kept. Each recovery doubles both (``stallWindow``),
    /// up to 8 s, until a read is answered within the first window again, so a path too slow for
    /// the probe is not rebound over and over (2026-12-07).
    nonisolated static let defaultStallAfter: Duration = .seconds(1)

    /// ``stallAfter``, doubled for each recovery since a read was last answered within it (up to
    /// eight times).
    var stallWindow: Duration { stallAfter * (1 << min(stallStrikes, 3)) }

    /// Reads that change nothing on the Mac: safe to ask again on a fresh channel.
    nonisolated static let steadyMethods: Set<String> = [
        "_acpmux/sessions", "_acpmux/watch", "_acpmux/harnesses", "_acpmux/info",
        "_acpmux/events", "_acpmux/models", "_acpmux/attachment", "_acpmux/status",
    ]

    /// The Mac's refusals of a channel that a fresh one answers: its credential, which the Mac app
    /// replaced with a newer one (``AgentStartCopy/replacedReason``; the next channel carries the
    /// new one), and its Full access, which the person changed since it connected
    /// (``AgentStartCopy/accessChangedReason``; the next channel is served by the setting now).
    nonisolated static let channelRefusals: Set<String> = [AgentStartCopy.replacedReason, AgentStartCopy.accessChangedReason]

    /// Failures of the channel or link itself (not the Mac's answer): worth a fresh channel. So
    /// are the Mac's ``channelRefusals``. A daemon take-over (``AcpmuxConnection/restartingCode``)
    /// is one: the next daemon answers the read again on the next channel (RFD 0082 path 5).
    nonisolated static func isChannelFailure(_ error: any Error) -> Bool {
        if let refused = error as? AcpmuxConnection.RPCError { return channelRefusals.contains(refused.reason ?? "") }
        guard let error = error as? LinkError else { return false }
        return ["timeout", "closed", "offline", "reply_timeout", "write_timeout", "eof", AcpmuxConnection.restartingCode]
            .contains(error.code)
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
        // Watched to its answer: a channel the probe found alive is watched again, so a read lost
        // after a slow first window is still noticed, not left to its 20 s deadline.
        if stallWatch, onStall != nil, Self.stallTracePath != nil { Self.traceStall("watch \(method)") }
        let watch: Task<Void, Never>? = stallWatch && onStall != nil ? Task { @MainActor [weak self] in
            while let self, self.connection === first {
                guard await Self.goesQuiet(first, for: self.stallWindow, clock: self.steadyClock) else { return }
                guard await self.recover(from: first, why: "stalled", method: method) else { return }
            }
        } : nil
        defer { watch?.cancel() }
        let asked = ContinuousClock.now
        do {
            let answer = try await body(first)
            if ContinuousClock.now - asked < stallAfter { stallStrikes = 0 }
            return answer
        } catch where (Self.isChannelFailure(error) || mayBeRefusedChannel(error)) && !Task.isCancelled {
            // A read that ran out its own deadline is probed like a stalled one (`recover`): a
            // channel that still answers keeps it, and the read fails alone.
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
    /// recovery. A channel already replaced needs none. True when the probe found it alive and it
    /// was kept.
    @discardableResult
    func recover(from stale: AcpmuxConnection, why: String, method: String) async -> Bool {
        if let recovering {
            await recovering.value
            return false
        }
        // The stalled channel is still bound, or it closed under a link that may still be up
        // (nothing else rebinds then; a link that is down makes `onStall` a no-op and its own
        // reconnect binds the next channel).
        guard connection === stale || connection == nil, let onStall else { return false }
        // A channel that is still open and has not answered ("stalled", "timeout") is asked a
        // cheap read first, whatever is in flight on it: answered (or anything else heard
        // meanwhile), it is alive and only slow, and the read keeps its own deadline; replacing it
        // would cut off the prompts and pages it is still working on and ask for them again on the
        // same path. Unanswered and silent, it is dead, and it is recovered. A closed channel has
        // nothing left to lose.
        if why == "stalled" || why == "timeout", await probe(stale) {
            log.info("acpmux read \(method, privacy: .public) slow on a live channel: not recovering")
            return true
        }
        // Asked again after the probe: another read may have recovered (or be recovering) the
        // channel while this one waited, and a channel already replaced must never be replaced
        // again (its new channel carries the retried reads). A watch cancelled meanwhile (its read
        // was answered) recovers nothing.
        if let recovering {
            await recovering.value
            return false
        }
        guard connection === stale || connection == nil, !Task.isCancelled else { return false }
        log.info("acpmux channel \(why, privacy: .public) on \(method, privacy: .public): recovering")
        ConnectivityTelemetry.shared.record(.hub, "channel_recover", outcome: .failure,
                                            fields: ["why": .text(why), "method": .text(method)])
        Self.traceStall("rebind why=\(why) method=\(method)")
        let task = Task { @MainActor in await onStall() }
        recovering = task
        if why == "stalled" || why == "timeout" { stallStrikes += 1 }
        await task.value
        if recovering == task { recovering = nil }
        return false
    }

    /// `CMUX_MOBILE_STALL_TRACE=<path>` (UI tests): each probe, its answer and each recovery is a
    /// line appended there, so a run says whether the stall watch fired on the normal path.
    nonisolated static let stallTracePath = ProcessInfo.processInfo.environment["CMUX_MOBILE_STALL_TRACE"]

    nonisolated static func traceStall(_ line: String) {
        guard let path = stallTracePath, let data = "\(Date().timeIntervalSince1970) \(line)\n".data(using: .utf8) else { return }
        if let handle = FileHandle(forWritingAtPath: path) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            FileManager.default.createFile(atPath: path, contents: data)
        }
    }

    /// ``answers(_:within:)`` for `stale`, one probe shared by every read that stalled on it.
    private func probe(_ stale: AcpmuxConnection) async -> Bool {
        if let probing, probing.channel == ObjectIdentifier(stale) { return await probing.task.value }
        let task = Task { @MainActor [stallWindow] in await Self.answers(stale, within: stallWindow) }
        probing = (ObjectIdentifier(stale), task)
        stallProbes += 1
        Self.traceStall("probe window=\(stallWindow)")
        let alive = await task.value
        Self.traceStall(alive ? "probe alive" : "probe silent")
        if let probing, probing.task == task { self.probing = nil }
        return alive
    }

    /// Whether `channel` still answers: a cheap idempotent read (the harness list), bounded, or
    /// another reply the Mac sent on it meanwhile (the probe's own answer may wait behind the
    /// replies queued before it on a loaded Mac or a slow path). Notifications do not count.
    static func answers(_ channel: AcpmuxConnection, within bound: Duration) async -> Bool {
        let heard = await channel.replyProgress
        if (try? await channel.request("_acpmux/harnesses", .object([:]), timeout: bound)) != nil { return true }
        return await channel.replyProgress != heard
    }

    /// Waits until `channel` answers nothing for a whole `quiet` (true: stalled), or the waiting
    /// task is cancelled (false: the read was answered). A reply or a part of one starts the wait
    /// again, so a read queued behind long pages or the parts of a large reply is never taken for
    /// a dead channel; notifications alone do not keep it alive. On the app's clock the silence
    /// counts from the last reply heard, not from the start of the window it came in: a reply to
    /// an earlier read landing just after this one was asked cost a second whole window
    /// (2026-12-19: a lost read was asked again 3.1 s after the ask at a 1 s window, not 2.1 s).
    static func goesQuiet(_ channel: AcpmuxConnection, for quiet: Duration, clock: any Clock<Duration>) async -> Bool {
        var heard = await channel.replyProgress
        var wait = quiet
        while true {
            do { try await clock.sleep(for: wait) } catch { return false }
            guard !Task.isCancelled else { return false }
            let now = await channel.replyProgress
            if now == heard { return true }
            heard = now
            wait = quiet
            if clock is ContinuousClock {
                let last = await channel.lastReplyAt
                wait = max(quiet - (ContinuousClock.now - last), .milliseconds(20))
            }
        }
    }
}
