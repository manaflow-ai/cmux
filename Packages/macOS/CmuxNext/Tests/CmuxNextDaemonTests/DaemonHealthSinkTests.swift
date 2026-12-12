import CmuxNextCompat
@testable import CmuxNextDaemon
import Testing

/// App health's daemon sink keeps its signals in order across the bind: one noted while the
/// buffered ones are delivered arrives after them, never before.
@Suite struct DaemonHealthSinkTests {
    @Test func aSignalNotedWhileTheBindDeliversArrivesAfterTheBufferedOnes() {
        let sink = DaemonHealthSink()
        sink.note(.started)
        sink.note(.restoring)
        let seen = Mutex<[DaemonHealthSink.Signal]>([])
        sink.bind { signal in
            seen.withLock { $0.append(signal) }
            // The owner answers while the bind still delivers the buffered start.
            if signal == .started { sink.note(.ready(pid: 7)) }
        }
        sink.note(.exited)
        #expect(seen.withLock { $0 } == [.started, .restoring, .ready(pid: 7), .exited])
    }

    /// 2026-11-13, after a self-update: the ensure's progress watch sees stdout writes on its own
    /// queue, so the last one (the ensure's JSON result) can arrive after the ensure returned and
    /// noted ready. App health then read a restore with no progress and, two minutes later, showed
    /// "Session service isn't responding" for an owner that answered. A write after the end is no
    /// progress.
    @Test func aProgressWriteAfterTheEnsureEndedIsNoRestore() {
        let sink = DaemonHealthSink()
        let seen = Mutex<[DaemonHealthSink.Signal]>([])
        sink.bind { signal in seen.withLock { $0.append(signal) } }
        let note = EnsureProgressNote(sink)
        note.progressed()
        note.end(.ready(pid: 7))
        note.progressed() // the result's write, seen late on the watch's queue
        #expect(seen.withLock { $0 } == [.started, .restoring, .ready(pid: 7)])

        // An ensure whose only write is its result, seen after the end: nothing but the outcome.
        let late = EnsureProgressNote(sink)
        seen.withLock { $0 = [] }
        late.end(.ready(pid: 8))
        late.progressed()
        #expect(seen.withLock { $0 } == [.ready(pid: 8)])
    }

    /// cmux#73990, Nightly 2026-12-03 at load ~120: one request timed out while the daemon answered hundreds of
    /// others, app health read it as a lost connection and its repair dropped the socket, failing every request in
    /// flight ("closed by client"), a Cloud start's among them, 5 times in 3.5 h. A timeout is a lost connection only
    /// once nothing was answered for ``DaemonHealthSink/answerSilence``, and only then may the repair drop the socket.
    @Test func aTimeoutBesideAnsweredRequestsIsNoLostConnection() {
        let clock = Mutex<Double>(1_000)
        let sink = DaemonHealthSink(now: { clock.withLock { $0 } })
        let seen = Mutex<[DaemonHealthSink.Signal]>([])
        sink.bind { signal in seen.withLock { $0.append(signal) } }
        #expect(!sink.answered(), "nothing answered yet")

        sink.noteRequest(timedOut: false)
        clock.withLock { $0 += 20 }
        sink.noteRequest(timedOut: true) // a slow put-session; others were answered 20 s ago
        #expect(seen.withLock { $0 }.isEmpty)
        #expect(sink.answered(), "the repair keeps the socket")

        clock.withLock { $0 += 5 }
        sink.noteRequest(timedOut: false) // the daemon keeps answering
        clock.withLock { $0 += DaemonHealthSink.answerSilence - 1 }
        sink.noteRequest(timedOut: true)
        #expect(seen.withLock { $0 }.isEmpty, "answered within the silence: still busy, not gone")

        // Nothing answered for the whole silence: the next timeout is the lost connection, and the repair may drop it.
        clock.withLock { $0 += 2 }
        #expect(!sink.answered())
        sink.noteRequest(timedOut: true)
        #expect(seen.withLock { $0 } == [.requestTimedOut])
        sink.noteRequest(timedOut: false)
        #expect(seen.withLock { $0 } == [.requestTimedOut, .requestAnswered])
        #expect(sink.answered())
    }

    /// A daemon that never answered says so on its first timeout, as before.
    @Test func aTimeoutBeforeAnyAnswerIsALostConnection() {
        let sink = DaemonHealthSink(now: { 5 })
        let seen = Mutex<[DaemonHealthSink.Signal]>([])
        sink.bind { signal in seen.withLock { $0.append(signal) } }
        sink.noteRequest(timedOut: true)
        #expect(seen.withLock { $0 } == [.requestTimedOut])
    }

    /// A Cloud start's step on this Mac's connection (its pin) asks again across a reconnect, within its budget:
    /// a socket app health dropped under it leaves `notConnected` until the reconnect is up. Other callers still fail
    /// at once on a connection that is down.
    @Test func aStepAcrossAReconnectAsksAgainUntilTheConnectionIsBack() async throws {
        let sends = Mutex(0)
        let answer = try await DaemonConnection.retryingLateReplies("pin", until: ContinuousClock.now + .seconds(10), acrossReconnect: true) { () async throws -> Int in
            let send = sends.withLock { $0 += 1; return $0 }
            if send == 1 { throw DaemonError.connectionClosed(reason: "closed by client") }
            if send == 2 { throw DaemonError.notConnected }
            return send
        }
        #expect(answer == 3)

        let once = Mutex(0)
        await #expect(throws: DaemonError.self) {
            _ = try await DaemonConnection.retryingLateReplies("pin", until: ContinuousClock.now + .seconds(10)) { () async throws -> Int in
                once.withLock { $0 += 1 }
                throw DaemonError.notConnected
            }
        }
        #expect(once.withLock { $0 } == 1, "no reconnect wait unless asked for")
    }
}
