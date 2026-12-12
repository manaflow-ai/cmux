import CmuxNextCompat
import CmuxNextWakeups
import Darwin
import Foundation
import os

/// The accept sources on the listening socket, the pause after an accept failure, and the stall watch beside them.
extension ControlSocketServer {
    /// Pauses the accept source after an accept failure that leaves the connection queued (EMFILE, ENFILE,
    /// ENOBUFS, ENOMEM): retrying at once would spin. The retry resumes it after a capped backoff.
    func pauseAccepting(errno code: Int32, listener: ListenerDescriptor) {
        let pause: (delay: Duration, first: Bool)? = state.withLock { state in
            guard state.listenerHandle === listener, let source = state.listener, !state.acceptSuspended else { return nil }
            state.acceptSuspended = true
            source.suspend()
            let first = state.acceptBackoff.attempt == 0
            let delay = state.acceptBackoff.next()
            state.retryDue = Self.uptime() &+ Self.nanoseconds(delay)
            return (delay, first)
        }
        guard let pause else { return }
        let exhausted = code == EMFILE || code == ENFILE
        if pause.first {
            let reason = String(cString: strerror(code))
            controlSocketLog.error("control socket accept failed: \(reason, privacy: .public); accepting again with backoff")
        }
        WakeupLedger.shared.record("ControlSocketServer.accept", reason: exhausted ? "descriptor exhaustion" : "accept failed")
        acceptRetry.schedule(after: pause.delay) { [weak self] in self?.resumeAccepting() }
    }

    func resumeAccepting() {
        state.withLock { state in
            guard state.acceptSuspended else { return }
            state.acceptSuspended = false
            state.retryDue = nil
            state.listener?.resume()
        }
    }

    /// The accept source of `listener`, not yet resumed. Each read source on the descriptor holds it; the last
    /// one's cancel closes it.
    func makeReadSource(_ listener: ListenerDescriptor, held: Bool = false) -> any DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: listener.value, queue: acceptQueue)
        if !held { listener.hold() }
        source.setEventHandler { [weak self] in self?.acceptPending(listener: listener) }
        source.setCancelHandler { listener.release() }
        return source
    }

    /// The stall watch of `listener`, not yet resumed: a second read source on the listening socket, on
    /// `watchQueue`, that never accepts (``acceptWatchFired(_:)``).
    func makeAcceptWatch(_ listener: ListenerDescriptor) -> any DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: listener.value, queue: watchQueue)
        listener.hold()
        // wakeup-allow: fires only when a connection arrives (with the accept source), then pauses until the check
        source.setEventHandler { [weak self] in self?.acceptWatchFired(listener) }
        source.setCancelHandler { listener.release() }
        return source
    }

    /// On `acceptQueue`, after a confirmed stall: a new accept source for the same listening socket replaces the
    /// one whose handler stopped running. The socket, its file and its waiting connections stay. False when the
    /// server stopped or moved to another socket meanwhile.
    func replaceAcceptSource(of listener: ListenerDescriptor) -> Bool {
        // Held under the lock while the server still serves it: the descriptor stays open for the new source.
        let held = state.withLock { state -> Bool in
            guard state.listener != nil, state.listenerHandle === listener else { return false }
            listener.hold()
            return true
        }
        guard held else { return false }
        let fresh = makeReadSource(listener, held: true)
        let old: (any DispatchSourceRead)? = state.withLock { state in
            guard let old = state.listener, state.listenerHandle === listener else { return nil }
            if state.acceptSuspended { old.resume() }  // a suspended source never runs its cancel handler
            state.acceptSuspended = false
            state.retryDue = nil
            fresh.resume()  // resumed before it is published: stop() may cancel it from another thread
            state.listener = fresh
            return old
        }
        guard let old else {
            fresh.resume()  // cancel needs an active source; its cancel only gives back its hold
            fresh.cancel()
            return false
        }
        acceptRetry.cancel()
        old.cancel()
        return true
    }

    // MARK: - Stall watch

    /// On `watchQueue`: a connection arrived (the accept source saw it too). The watch pauses itself and, after
    /// ``stallConfirmation``, checks that the accept handler ran (``checkAcceptStall(_:runsBefore:)``). No timer
    /// runs while no connection arrives: an idle app gets no wakeup from it.
    ///
    /// Why (cmux NIGHTLY, 2026-12-02): its accept handler stopped running while the app ran. The listening socket
    /// stayed open, 64 of 64 connections waited in its backlog, no thread ran on the accept queue, and every
    /// connect was refused until the app quit.
    func acceptWatchFired(_ listener: ListenerDescriptor) {
        let runs: UInt64? = state.withLock { state in
            guard state.listenerHandle === listener, let watch = state.acceptWatch, !state.acceptWatchSuspended else { return nil }
            state.acceptWatchSuspended = true
            watch.suspend()
            return state.acceptRuns
        }
        guard let runs else { return }
        scheduleStallCheck(listener, runsBefore: runs, seen: false)
    }

    func scheduleStallCheck(_ listener: ListenerDescriptor, runsBefore: UInt64, seen: Bool) {
        let queue = watchQueue
        stallCheck.schedule(after: stallConfirmation, reason: "accept stall check") { [weak self] in
            queue.async { [weak self] in self?.checkAcceptStall(listener, runsBefore: runsBefore, seen: seen) }
        }
    }

    /// Counts a stall fault; true when this one is logged (the 1st, 2nd, 4th, 8th, ...).
    func shouldLogStallFault() -> Bool {
        state.withLock { state in
            state.stallFaults &+= 1
            return state.stallFaults & (state.stallFaults &- 1) == 0
        }
    }

    /// On `watchQueue`, ``stallConfirmation`` after a connection arrived. A listener paused past its retry's due
    /// time accepts again; connections still waiting with no run of the accept handler since, at two checks in a
    /// row (`seen`: the first one found them; a connection that arrived just before one check is not a stall), get
    /// a new accept source on the same socket, which accepts them. Each case logs a fault. Then the watch listens
    /// again.
    func checkAcceptStall(_ listener: ListenerDescriptor, runsBefore: UInt64, seen: Bool) {
        let path = configuration.path
        let (current, suspended, retryDue, runs, recoveryQueued) = state.withLock {
            ($0.listenerHandle === listener, $0.acceptSuspended, $0.retryDue, $0.acceptRuns, $0.recoveryQueued)
        }
        guard current else { return }  // stopped, or a new socket with its own watch
        if suspended {
            // Paused on an accept failure: its retry resumes it. Past the retry's due time it was lost.
            if let retryDue, Self.uptime() > retryDue &+ Self.nanoseconds(stallConfirmation) {
                if shouldLogStallFault() { controlSocketLog.fault("control socket \(path, privacy: .public): the listener stayed paused past its retry; accepting again") }
                resumeAccepting()
            }
        } else if runs == runsBefore, Self.hasWaitingConnection(listener.value) {
            if !seen {
                scheduleStallCheck(listener, runsBefore: runsBefore, seen: true)
                return  // the watch stays paused until the second check
            }
            if recoveryQueued {
                if shouldLogStallFault() { controlSocketLog.fault("control socket \(path, privacy: .public): the accept queue is blocked; connections wait and the recovery has not run") }
            } else {
                if shouldLogStallFault() { controlSocketLog.fault("control socket \(path, privacy: .public): a connection waited \(self.stallConfirmation, privacy: .public) with no accept: the listener's read source stopped firing; a new one takes over") }
                WakeupLedger.shared.record("ControlSocketServer.stallCheck", reason: "accept stalled")
                state.withLock { $0.recoveryQueued = true }
                acceptQueue.async { [weak self] in
                    guard let self else { return }
                    let replaced = self.replaceAcceptSource(of: listener)
                    self.state.withLock { $0.recoveryQueued = false }
                    if replaced { self.acceptPending(listener: listener) }
                }
            }
        }
        state.withLock { state in
            guard state.listenerHandle === listener, state.acceptWatchSuspended else { return }
            state.acceptWatchSuspended = false
            state.acceptWatch?.resume()
        }
    }

    static func uptime() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    static func nanoseconds(_ duration: Duration) -> UInt64 {
        let (seconds, attoseconds) = duration.components
        guard seconds >= 0 else { return 0 }
        return UInt64(clamping: seconds).multipliedReportingOverflow(by: 1_000_000_000).partialValue
            &+ UInt64(clamping: attoseconds / 1_000_000_000)
    }

    #if DEBUG
    /// Tests: the listener's accept source stops firing without the server knowing, as cmux NIGHTLY's did on
    /// 2026-12-02. The listening socket stays open (the stall watch holds it) and keeps queueing connections.
    func silenceAcceptSourceForTesting() {
        state.withLock { $0.listener?.cancel() }
    }

    /// Tests: the listener paused on an accept failure and its retry was lost.
    func pauseAcceptingWithoutRetryForTesting() {
        state.withLock { state in
            guard let listener = state.listener, !state.acceptSuspended else { return }
            state.acceptSuspended = true
            state.retryDue = Self.uptime()
            listener.suspend()
        }
    }
    #endif

    /// Whether a connection waits in `listener`'s backlog (a zero-timeout `poll`).
    static func hasWaitingConnection(_ listener: Int32) -> Bool {
        let readable = Int16(truncatingIfNeeded: POLLIN)
        var entry = pollfd(fd: listener, events: readable, revents: 0)
        return poll(&entry, 1, 0) == 1 && entry.revents & readable != 0
    }
}

/// A listening descriptor shared by the read sources on it (the accept source, the stall watch, an accept source
/// that replaced a stalled one). Each source holds it from its creation to its cancel; the last cancel closes it,
/// so no source ever reads a closed or reused descriptor.
final class ListenerDescriptor: Sendable {
    let value: Int32
    private let holds = Mutex(0)

    init(_ value: Int32) { self.value = value }

    func hold() { holds.withLock { $0 += 1 } }

    func release() {
        let last = holds.withLock { holds -> Bool in
            holds -= 1
            return holds == 0
        }
        if last { close(value) }
    }
}
