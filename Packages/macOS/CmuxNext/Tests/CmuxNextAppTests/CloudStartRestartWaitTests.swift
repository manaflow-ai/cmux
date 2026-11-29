import CmuxNextApp
import CmuxNextCloud
import CmuxNextDaemon
import CmuxNextDaemonService
import Testing

@MainActor @Suite(.timeLimit(.minutes(1)))
struct CloudStartRestartWaitTests {
    /// Cloud chat proof run 46245954782 (prod, 2026-11-29): the app's keyed acpmux restart answered, the start went out
    /// 6 ms later, and the old acpmux, still stopping, refused it and the one more try sent at once (`daemon.restarting`
    /// twice), so the new machine was deleted. Here the old acpmux refuses every start for its first 1.5 s: the one try
    /// at once fails as it did, and the start that waits out the restart pauses, growing, and starts on the new acpmux.
    @Test func aStartSentIntoTheAppsOwnAcpmuxRestartWaitsItOut() async throws {
        let restarting = AgentRemoteStartRefusal(code: "agent_session.refused", machine: "ccp", reason: "daemon.restarting")
        let clock = RestartPauseClock(start: .milliseconds(6)) // sent 6 ms after the keyed restart answered
        let stopping = Duration.milliseconds(1_500) // the old acpmux's stop
        func start() throws -> String { if clock.now.offset < stopping { throw restarting }; return "session" }

        var tries = 0
        await #expect(throws: AgentRemoteStartRefusal.self) {
            _ = try await CloudWait.retriedOnce({ tries += 1; return try start() }, closed: CloudWait.linkDropped, relink: { true })
        }
        #expect(tries == 2, "the one try at once lands in the same stop")

        tries = 0
        var relinks = 0
        let started = try await CloudWait.retriedThroughRestart({ tries += 1; return try start() }, closed: CloudWait.linkDropped,
                                                                relinkAfter: { _ in relinks += 1; return true }, clock: clock)
        #expect(started == "session")
        #expect(clock.slept == [.milliseconds(250), .milliseconds(500), .milliseconds(1_000)])
        #expect(tries == 4)
        #expect(relinks == 0, "a restarting refusal waits, it does not relink a link that held")

        // A restart that never ends is given up, with the refusal, once the pauses are spent.
        let endless = RestartPauseClock(start: .zero)
        tries = 0
        await #expect(throws: AgentRemoteStartRefusal.self) {
            _ = try await CloudWait.retriedThroughRestart({ tries += 1; throw restarting } as () async throws -> String,
                                                          closed: CloudWait.linkDropped, relinkAfter: { _ in true }, clock: endless)
        }
        #expect(tries == 1 + CloudWait.restartPauses(restarting).count)
        #expect(endless.slept == CloudWait.restartPauses(restarting))
        #expect(endless.slept.reduce(.zero, +) < CloudWait.relinkWait, "bounded inside the relink wait")

        // An EOF keeps its one relink and one more try, with no pause.
        let eof = RestartPauseClock(start: .zero)
        tries = 0; relinks = 0
        let reopened = try await CloudWait.retriedThroughRestart({ tries += 1; if tries == 1 { throw DaemonError.connectionClosed(reason: "EOF") }; return "session" },
                                                                 closed: CloudWait.linkDropped, relinkAfter: { _ in relinks += 1; return true }, clock: eof)
        #expect(reopened == "session")
        #expect((tries, relinks) == (2, 1))
        #expect(eof.slept.isEmpty)
    }
}

/// A clock whose sleeps return at once, advance its time and are recorded (``CloudWait/retriedThroughRestart(_:closed:relinkAfter:clock:)``).
private final class RestartPauseClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private(set) var now: Instant
    private(set) var slept: [Duration] = []
    var minimumResolution: Duration { .nanoseconds(1) }

    init(start: Duration) { now = Instant(offset: start) }

    func sleep(until deadline: Instant, tolerance _: Duration?) async throws {
        slept.append(now.duration(to: deadline))
        now = deadline
    }
}
