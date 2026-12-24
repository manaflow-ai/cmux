import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Leo 2026-11-21: "i keep seeing "the mac didnt answer in time" i dont want to see that + just
/// fix the connection to be smoother better faster". A replayed link: the three ways a chat-list
/// read reached the person as an error, each run against the hub as it was (`steadyReads` off:
/// the request goes to the channel as it is, and fails when it fails) and as it is now (waits
/// for a channel coming back; a stalled or closed read recovers the channel once and is asked
/// again). Each prints one `LINKBENCH {json}` line: answered, errors the person would see, and
/// the median time to the answer (or to the error).
///
/// Deadlines are a tenth of the app's (a 2 s read instead of 20 s, a 0.6 s stall instead of 1 s,
/// a 1 s grace instead of 10 s), so the suite stays quick; the shape is the same. The steady
/// hub's grace and stall watch run on a ``LinkTestClock`` the scenario moves once the read waits on
/// it, so what they assert is the same on a loaded runner (T38: the grace ran out before a busy
/// runner brought the channel back, and `during_reconnect` answered 0 of 5); the medians they
/// print are wall-clock time and only printed.
@MainActor
@Suite(.serialized) struct LinkSmoothnessBenchTests {
    static let trials = 5
    static let readTimeout: Duration = .seconds(2)

    /// A Mac's acpmux channel. `healthy` answers everything; `quiet` answers the bind
    /// (`initialize`, the watch) and then nothing; `busy` is alive but slow (it answers the bind
    /// and the harness list, nothing else); `closing` closes when asked for the list; `loaded`
    /// sends the list as a large reply in parts, one every 100 ms over ``loadedAnswerDelay`` (a
    /// long page on a slow path); `chatty` keeps sending notifications every 100 ms and answers
    /// nothing (its request handling wedged while its event fan-out runs); `thinking` answers the
    /// harness list at once and the list after ``thinkingDelay`` with nothing between (a Mac
    /// reading a long log for a page before it sends a byte of it).
    final class BenchMac: LinkChannel, @unchecked Sendable {
        enum Mode { case healthy, quiet, busy, closing, loaded, chatty, restarting, thinking }
        /// A flag read from the Mac's own tasks: whether the channel closed, whether the chatty
        /// stream started.
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            var isSet: Bool { lock.withLock { value } }
            /// Sets it; true when it was not set before.
            @discardableResult func set() -> Bool { lock.withLock { defer { value = true }; return !value } }
        }
        private let closed = Flag()
        private let streaming = Flag()
        private let restarted = Flag()
        /// `restarting`: the Mac's host closed the channel as its acpmux daemon is taken over.
        var closedBy: LinkError? {
            restarted.isSet ? LinkError(code: AcpmuxConnection.restartingCode, message: "acpmux is restarting") : nil
        }
        static let loadedAnswerDelay: Duration = .milliseconds(1500)
        static let thinkingDelay: Duration = .milliseconds(3500)
        let id: UInt32 = 1
        let mode: Mode
        private let inbox: AsyncStream<Data>
        private let continuation: AsyncStream<Data>.Continuation
        private var iterator: AsyncStream<Data>.AsyncIterator

        init(_ mode: Mode) {
            self.mode = mode
            (inbox, continuation) = AsyncStream.makeStream()
            iterator = inbox.makeAsyncIterator()
        }

        func send(_ data: Data) async throws {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return }
            let id = object["id"].map { "\($0)" } ?? "null"
            func reply(_ result: String) { continuation.yield(Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8)) }
            switch method {
            case "initialize": reply(#"{"protocolVersion":1}"#)
            case "_acpmux/watch": reply(#"{"sessions":[{"sessionId":"s1","name":"s1","harness":"fake","cwd":"/tmp","status":"idle"}]}"#)
            default:
                switch mode {
                case .healthy where method == "_acpmux/sessions":
                    reply(#"{"sessions":[{"sessionId":"s1","harness":"fake"}],"nextCursor":null}"#)
                case .healthy: reply("{}")
                case .busy where method == "_acpmux/harnesses", .thinking where method == "_acpmux/harnesses":
                    reply(#"{"harnesses":[]}"#)
                case .thinking where method == "_acpmux/sessions":
                    let answer = Data(#"{"jsonrpc":"2.0","id":\#(id),"result":{"sessions":[{"sessionId":"s1","harness":"fake"}],"nextCursor":null}}"#.utf8)
                    let continuation = continuation
                    Task {
                        try? await Task.sleep(for: Self.thinkingDelay) // test: the Mac's time reading the log, not a sync
                        continuation.yield(answer)
                    }
                case .loaded where method == "_acpmux/sessions":
                    let continuation = continuation
                    // As the link sends a message larger than one frame: full-size frames, then
                    // the rest (PROTOCOL.md "Link"), 15 parts in all.
                    let size = AcpmuxConnection.MessageJoiner.chunk
                    let filler = String(repeating: "x", count: size * 14)
                    let whole = Data(#"{"jsonrpc":"2.0","id":\#(id),"result":{"sessions":[{"sessionId":"s1","harness":"fake","note":"\#(filler)"}],"nextCursor":null}}"#.utf8)
                    Task {
                        for start in stride(from: 0, to: whole.count, by: size) {
                            continuation.yield(whole.subdata(in: start..<min(start + size, whole.count)))
                            try? await Task.sleep(for: .milliseconds(100)) // test: the Mac's frame cadence, not a sync
                        }
                    }
                case .chatty where streaming.set():
                    // The first request starts the stream; it runs until the channel closes.
                    let continuation = continuation
                    let closed = closed
                    Task {
                        while !closed.isSet {
                            continuation.yield(Data(#"{"jsonrpc":"2.0","method":"session/update","params":{}}"#.utf8))
                            try? await Task.sleep(for: .milliseconds(100)) // test: the Mac's event cadence, not a sync
                        }
                    }
                case .quiet, .busy, .loaded, .chatty, .thinking: break
                case .closing: continuation.finish()
                case .restarting:
                    // The daemon closed its WebSocket with 1012 before it answered.
                    restarted.set()
                    continuation.finish()
                }
            }
        }

        func receive() async throws -> Data? { await iterator.next() }
        func close(code: String, reason: String) async { closed.set(); continuation.finish() }
    }

    struct Outcome {
        var answered = 0
        var errors: [String] = []
        var millis: [Double] = []
        var median: Double { millis.sorted()[millis.count / 2] }
    }

    func hub(steady: Bool, clock: any Clock<Duration> = ContinuousClock()) -> AcpmuxHub {
        let hub = AcpmuxHub()
        hub.steadyReads = steady
        hub.readyGrace = .seconds(1)
        hub.stallAfter = .milliseconds(600)
        hub.steadyClock = clock
        return hub
    }

    /// One chat-list read as the Chats list asks for it, timed. `moving`: once the read waits on
    /// the hub's steady clock (its stall watch, or its grace for a channel), that clock moves by
    /// the given time, as the app's would.
    func read(_ hub: AcpmuxHub, into outcome: inout Outcome, moving: (clock: LinkTestClock, by: Duration)? = nil) async {
        let clock = ContinuousClock()
        let start = clock.now
        let request = Task { @MainActor in
            try await hub.request("_acpmux/sessions", .object(["limit": .number(100)]), timeout: Self.readTimeout)
        }
        if let moving {
            var watchdog = AwakeDeadline(.seconds(60))
            while moving.clock.nextDeadline == nil, watchdog.hasTimeLeft() {
                try? await Task.sleep(for: .milliseconds(2)) // test: the poll interval of a watchdog wait, not a timing
            }
            moving.clock.advance(by: moving.by)
        }
        do {
            _ = try await request.value
            outcome.answered += 1
        } catch {
            outcome.errors.append((error as? LinkError)?.code ?? "other")
        }
        let elapsed = start.duration(to: clock.now)
        outcome.millis.append(Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
    }

    func report(_ scenario: String, _ steady: Bool, _ outcome: Outcome) {
        let line: [String: Any] = [
            "scenario": scenario, "build": steady ? "after" : "before", "trials": Self.trials,
            "answered": outcome.answered, "visible_errors": outcome.errors.count,
            "error_codes": Array(Set(outcome.errors)).sorted(), "median_ms": Int(outcome.median.rounded()),
        ]
        let json = (try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        print("LINKBENCH \(json)")
        // The simulator step keeps attachments in its evidence (kit-attachments/), not stdout.
        Attachment.record("LINKBENCH \(json)\n", named: "linkbench-\(scenario)-\(steady ? "after" : "before").txt")
    }

    /// The `acpmux` channel goes quiet while the Mac's link stays up (its heartbeat probes the
    /// link, not the channel). Recovery here is what the coordinator does: a fresh channel.
    func quietChannel(steady: Bool, stalls: inout Int) async -> Outcome {
        var outcome = Outcome()
        for _ in 0..<Self.trials {
            let clock = LinkTestClock()
            let hub = hub(steady: steady, clock: clock)
            await hub.bind(BenchMac(.quiet))
            var recovered = 0
            hub.onStall = { recovered += 1; await hub.bind(BenchMac(.healthy)) }
            // The steady read's stall watch waits on the clock: the read stalls past it.
            await read(hub, into: &outcome, moving: steady ? (clock, hub.stallAfter) : nil)
            stalls += recovered
            await hub.bind(nil)
            clock.stop()
        }
        return outcome
    }

    /// The channel closes under the read (the Mac's acpmux restarted, the stream reset).
    func closedChannel(steady: Bool) async -> Outcome {
        var outcome = Outcome()
        for _ in 0..<Self.trials {
            let hub = hub(steady: steady)
            await hub.bind(BenchMac(.closing))
            hub.onStall = { await hub.bind(BenchMac(.healthy)) }
            await read(hub, into: &outcome)
            await hub.bind(nil)
        }
        return outcome
    }

    /// The read is asked while the link comes back (every foreground after the app was in the
    /// background redials): the channel is bound 300 ms later. The grace's clock does not move
    /// here, so the steady read waits for the channel however late a busy runner brings it back;
    /// `aMacThatIsGoneStillSaysSoWithinTheGrace` is the grace's own test.
    func duringReconnect(steady: Bool) async -> Outcome {
        var outcome = Outcome()
        for _ in 0..<Self.trials {
            let clock = LinkTestClock()
            let hub = hub(steady: steady, clock: clock)
            let comesBack = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300)) // test: the modeled redial, 300 ms
                await hub.bind(BenchMac(.healthy))
            }
            await read(hub, into: &outcome)
            await comesBack.value
            await hub.bind(nil)
            clock.stop()
        }
        return outcome
    }

    /// The Mac is really gone: the read still fails, after the grace, never forever. The grace
    /// is on the hub's clock, moved by exactly the grace once the read waits for a channel.
    func macGone(steady: Bool) async -> Outcome {
        var outcome = Outcome()
        for _ in 0..<Self.trials {
            let clock = LinkTestClock()
            let hub = hub(steady: steady, clock: clock)
            await read(hub, into: &outcome, moving: steady ? (clock, hub.readyGrace) : nil)
            clock.stop()
        }
        return outcome
    }

    @Test(.timeLimit(.minutes(1))) func aQuietChannelIsReplacedAndTheReadAnswers() async {
        var stalls = 0
        let before = await quietChannel(steady: false, stalls: &stalls)
        #expect(stalls == 0)
        let after = await quietChannel(steady: true, stalls: &stalls)
        report("quiet_channel", false, before)
        report("quiet_channel", true, after)
        #expect(before.errors.count == Self.trials)
        #expect(after.answered == Self.trials)
        // Each read recovered its channel once, at the stall bound (the clock moved only that far).
        #expect(stalls == Self.trials)
    }

    @Test func aClosedChannelIsReplacedAndTheReadAnswers() async {
        let before = await closedChannel(steady: false)
        let after = await closedChannel(steady: true)
        report("closed_channel", false, before)
        report("closed_channel", true, after)
        #expect(before.errors.count == Self.trials)
        #expect(after.answered == Self.trials)
    }

    @Test(.timeLimit(.minutes(1))) func aReadDuringAReconnectWaitsForTheChannel() async {
        let before = await duringReconnect(steady: false)
        let after = await duringReconnect(steady: true)
        report("during_reconnect", false, before)
        report("during_reconnect", true, after)
        #expect(before.errors.count == Self.trials)
        #expect(after.answered == Self.trials)
    }

    /// Within the grace: the hub's clock moves by the grace and no further, and the read fails
    /// (a read that waited past it would hang to the time limit).
    @Test(.timeLimit(.minutes(1))) func aMacThatIsGoneStillSaysSoWithinTheGrace() async {
        let before = await macGone(steady: false)
        let after = await macGone(steady: true)
        report("mac_gone", false, before)
        report("mac_gone", true, after)
        #expect(before.answered == 0 && after.answered == 0)
        #expect(after.errors == Array(repeating: "offline", count: Self.trials))
    }

    /// A read that takes longer than the stall bound on a channel still delivering other frames
    /// is slow, not stalled: it is never rebound and answers on its own channel. Before, it was
    /// rebound after 6 s whatever the channel delivered, which threw the Mac's work away and asked
    /// again on the same slow path (a user's Wi-Fi-to-cellular log, 2026-12-07: five rebinds in
    /// ten minutes, 18 to 39 s each with nothing loading while the Mac showed as connected).
    @Test func aSlowReadOnAChannelStillDeliveringIsNotRebound() async {
        let hub = hub(steady: true)
        await hub.bind(BenchMac(.loaded))
        var stalls = 0
        hub.onStall = { stalls += 1; await hub.bind(BenchMac(.healthy)) }
        var outcome = Outcome()
        await read(hub, into: &outcome)
        report("loaded_mac", true, outcome)
        #expect(stalls == 0, "a channel still delivering frames is not stalled")
        #expect(outcome.answered == 1)
        // Answered by the loaded channel itself (a rebound healthy one answers at about 600 ms).
        #expect(outcome.median >= 1400)
    }

    /// A read slow on a channel that still answers the probe is left to its own deadline even with
    /// no write in flight: the channel is alive, and replacing it only asks everything again.
    @Test func aSlowReadOnALiveChannelIsNotReboundWithoutAWrite() async {
        let hub = hub(steady: true)
        await hub.bind(BenchMac(.busy))
        var stalls = 0
        hub.onStall = { stalls += 1; await hub.bind(BenchMac(.healthy)) }
        var outcome = Outcome()
        await read(hub, into: &outcome)
        #expect(stalls == 0, "a channel that answers the probe is alive")
        #expect(outcome.answered == 0)
        #expect(outcome.errors == ["timeout"])
    }

    /// At the app's own stall time (1 s), a read the Mac is still working on, silent for 3.5 s
    /// before its answer, is never rebound: the channel answers the probe each quiet second, and
    /// the read is answered on it. A rebind would throw that work away and ask for it again.
    @Test func aReadTheMacIsStillWorkingOnIsNotReboundAtTheAppsStallTime() async throws {
        let hub = AcpmuxHub()
        #expect(hub.stallAfter == AcpmuxHub.defaultStallAfter)
        await hub.bind(BenchMac(.thinking))
        var stalls = 0
        hub.onStall = { stalls += 1; await hub.bind(BenchMac(.healthy)) }
        let start = ContinuousClock.now
        _ = try await hub.request("_acpmux/sessions", .object(["limit": .number(100)]), timeout: .seconds(20))
        #expect(stalls == 0, "a channel that answers the probe is alive")
        #expect(ContinuousClock.now - start >= BenchMac.thinkingDelay, "answered by the thinking channel itself")
    }

    /// A channel whose Mac keeps sending notifications but answers nothing (its request handling
    /// wedged, its event fan-out still running) is dead for reads: notifications are not answers.
    /// It is probed, the probe goes unanswered, and the read answers on a fresh channel.
    @Test func aChannelSendingOnlyNotificationsIsStillRecovered() async {
        let hub = hub(steady: true)
        await hub.bind(BenchMac(.chatty))
        var stalls = 0
        hub.onStall = { stalls += 1; await hub.bind(BenchMac(.healthy)) }
        var outcome = Outcome()
        await read(hub, into: &outcome)
        #expect(stalls == 1, "notifications are not replies")
        #expect(outcome.answered == 1)
    }

    /// Two reads stalled on one dead channel share its probe and its recovery: the channel is
    /// replaced once, and the second read's late probe never replaces the new, healthy channel
    /// that carries the first read's retry.
    @Test func twoReadsStalledOnOneChannelRecoverItOnce() async {
        let hub = hub(steady: true)
        await hub.bind(BenchMac(.quiet))
        var stalls = 0
        hub.onStall = { stalls += 1; await hub.bind(BenchMac(.healthy)) }
        let first = Task { @MainActor in
            try await hub.request("_acpmux/sessions", .object(["limit": .number(100)]), timeout: Self.readTimeout)
        }
        try? await Task.sleep(for: .milliseconds(200)) // test: the second read starts later, as in the field
        let second = Task { @MainActor in
            try await hub.request("_acpmux/sessions", .object(["limit": .number(100)]), timeout: Self.readTimeout)
        }
        let answers = [await first.result, await second.result]
        #expect(stalls == 1, "one recovery for one dead channel")
        #expect(answers.allSatisfy { (try? $0.get()) != nil })
    }

    /// RFD 0082 path 5: the Mac's acpmux daemon is taken over under a status read (it closes its
    /// WebSocket with 1012 before it answers, and the Mac's host closes the channel as
    /// `restarting`). The read is asked again on the next channel and answered there; a mutation
    /// cut the same way is never sent twice and fails as `restarting`.
    @Test(.timeLimit(.minutes(1))) func aStatusReadCutByATakeOverIsAnsweredOnTheNextChannel() async throws {
        let hub = hub(steady: true)
        await hub.bind(BenchMac(.restarting))
        let first = try #require(hub.connection)
        var recovered = 0
        hub.onStall = { recovered += 1; await hub.bind(BenchMac(.healthy)) }
        _ = try await hub.request("_acpmux/status", .object([:]), timeout: Self.readTimeout)
        #expect(await first.endedByRestart, "the channel ended as a take-over, not a plain close")
        #expect(recovered == 1)
        #expect(hub.connection !== first)

        await hub.bind(BenchMac(.restarting))
        var stalls = 0
        hub.onStall = { stalls += 1 }
        do {
            _ = try await hub.request("session/new", .object([:]), timeout: Self.readTimeout)
            Issue.record("a mutation cut by a take-over was answered")
        } catch {
            #expect((error as? LinkError)?.code == AcpmuxConnection.restartingCode)
        }
        #expect(stalls == 0, "a mutation is never asked again")
        await hub.bind(nil)
    }

    /// RFD 0082 path 5: a channel that ended for a take-over is reopened at once, with no wait on
    /// the keeper's clock; one that just closed still waits its first backoff step.
    @Test(.timeLimit(.minutes(1))) func aChannelEndedByATakeOverIsReopenedAtOnce() async {
        let clock = LinkTestClock()
        defer { clock.stop() }
        let hub = hub(steady: true, clock: clock)
        hub.downByRestart = true
        let keeper = AgentsChannelKeeper()
        keeper.keep(hub, clock: clock, canTry: { true }, reopen: { await hub.bind(BenchMac(.healthy)) })
        var watchdog = AwakeDeadline(.seconds(30))
        while !hub.isReady, watchdog.hasTimeLeft() {
            try? await Task.sleep(for: .milliseconds(2)) // test: the poll interval of a watchdog wait, not a timing
        }
        #expect(hub.isReady, "reopened with the clock not moved")
        #expect(!hub.downByRestart, "the next bind clears it")
        await hub.bind(nil)

        let plain = AcpmuxHub()
        let slow = AgentsChannelKeeper()
        slow.keep(plain, clock: clock, canTry: { true }, reopen: { await plain.bind(BenchMac(.healthy)) })
        var waits = AwakeDeadline(.seconds(30))
        while clock.nextDeadline == nil, waits.hasTimeLeft() {
            try? await Task.sleep(for: .milliseconds(2)) // test: the poll interval of a watchdog wait, not a timing
        }
        #expect(!plain.isReady, "a plain close waits its backoff")
        slow.stop()
        #expect(AgentsChannelKeeper.delay(attempt: 0, restarting: true) == .zero)
        #expect(AgentsChannelKeeper.delay(attempt: 0, restarting: false) == .milliseconds(500))
        let quickTries = AgentsChannelKeeper.restartDelays.prefix(21).reduce(Duration.zero, +)
        #expect(quickTries <= .seconds(5), "the quick tries cover a take-over's gap")
    }

    /// A mutation is never sent twice: a quiet channel's `session/new` fails at its deadline,
    /// recovers nothing and is not asked again.
    @Test func aMutationIsNeverRetried() async {
        let hub = hub(steady: true)
        await hub.bind(BenchMac(.quiet))
        var stalls = 0
        hub.onStall = { stalls += 1 }
        await #expect(throws: LinkError.self) {
            _ = try await hub.request("session/new", .object([:]), timeout: .milliseconds(300))
        }
        #expect(stalls == 0)
    }

    /// A read slow behind a prompt or mutation still in flight never replaces the channel: that
    /// would cut the write off on a channel that is only slow. The read keeps its own deadline,
    /// and the write keeps its channel to the end.
    @Test func aReadSlowBehindAWriteLeavesTheChannelAlone() async {
        let hub = hub(steady: true)
        let mac = BenchMac(.busy)
        await hub.bind(mac)
        var stalls = 0
        hub.onStall = { stalls += 1; await hub.bind(BenchMac(.healthy)) }
        let write = Task { @MainActor in
            try await hub.request("session/new", .object([:]), timeout: .seconds(3))
        }
        await Task.yield()
        var outcome = Outcome()
        await read(hub, into: &outcome)
        #expect(stalls == 0, "no rebind while a write is in flight")
        #expect(outcome.answered == 0)
        #expect(outcome.errors.count == 1)
        // The write ran to its own deadline on the channel it was sent on.
        await #expect(throws: LinkError.self) { _ = try await write.value }
        #expect(stalls == 0)
    }

    /// A channel that is dead under a write (it answers nothing, not even the cheap probe) is
    /// still recovered: the write is lost with it either way, and the read answers on the new one.
    @Test func aDeadChannelUnderAWriteIsStillRecovered() async {
        let hub = hub(steady: true)
        await hub.bind(BenchMac(.quiet))
        var stalls = 0
        hub.onStall = { stalls += 1; await hub.bind(BenchMac(.healthy)) }
        let write = Task { @MainActor in
            try await hub.request("session/new", .object([:]), timeout: .seconds(3))
        }
        await Task.yield()
        var outcome = Outcome()
        await read(hub, into: &outcome)
        #expect(stalls == 1)
        #expect(outcome.answered == 1)
        await #expect(throws: (any Error).self) { _ = try await write.value }
    }

    /// A prompt answered before its `reply(to:)` is asked for is no longer in flight: it never
    /// keeps a later stalled read from recovering the channel.
    @Test func anAnsweredSubmitIsNoLongerAWriteInFlight() async throws {
        let hub = hub(steady: true)
        await hub.bind(BenchMac(.healthy))
        let (connection, id) = try await hub.submit("session/prompt", .object([:]))
        var watchdog = AwakeDeadline(.seconds(60))
        while await connection.hasWritesInFlight, watchdog.hasTimeLeft() {
            try await Task.sleep(for: .milliseconds(10)) // test: the poll interval of a watchdog wait, not a timing
        }
        #expect(await connection.hasWritesInFlight == false)
        _ = try await connection.reply(to: id)
        #expect(await connection.hasWritesInFlight == false)
    }
}
