import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// A raw-line query can end three ways, and the reconcile treats them differently.
///
/// It used to see two: lines, or nil. A `%error` and a timeout both produced the nil, so the
/// reconcile's bounded retry re-sent a command the server had already rejected, and that retry
/// asks to reconnect when it times out — which drops a control stream that was answering fine.
@MainActor
@Suite struct RemoteTmuxRawQueryOutcomeTests {

    private func makeConnection() -> RemoteTmuxControlConnection {
        RemoteTmuxControlConnection(host: RemoteTmuxHost(destination: "user@host"), sessionName: "work")
    }

    /// Registers a raw query on the correlation FIFO and returns what the connection reports for it.
    /// The recorder is an array rather than a single value so a double-resume would be visible.
    private func outcomes(
        of resolve: (RemoteTmuxControlConnection) -> Void
    ) -> [RemoteTmuxRawQueryOutcome] {
        let connection = makeConnection()
        var recorded: [RemoteTmuxRawQueryOutcome] = []
        let token = UUID()
        connection.rawQueryCompletions[token] = { recorded.append($0) }
        connection.pendingCommands.append(.rawQuery(token))
        resolve(connection)
        #expect(connection.rawQueryCompletions[token] == nil, "the completion outlived its query")
        return recorded
    }

    @Test func anAnsweredQueryReportsItsLines() {
        let recorded = outcomes { $0.handleCommandResult(lines: ["cmux-view-1", "work"], isError: false) }
        #expect(recorded.count == 1)
        #expect(recorded.first?.lines == ["cmux-view-1", "work"])
    }

    @Test func aRejectedQueryCarriesTheErrorRatherThanReadingAsSilence() throws {
        let recorded = outcomes { $0.handleCommandResult(lines: ["can't find session: work"], isError: true) }
        #expect(recorded.count == 1)
        let outcome = try #require(recorded.first)
        var errorLines: [String]?
        if case let .error(lines) = outcome { errorLines = lines }
        #expect(errorLines == ["can't find session: work"], "got \(outcome)")
        // The rejection must not be readable as a reply: `lines` is what callers switch on.
        #expect(outcome.lines == nil)
    }

    @Test func aStreamResetLeavesTheQueryUnanswered() throws {
        let recorded = outcomes { $0.failPendingActivityQueries() }
        #expect(recorded.count == 1)
        let outcome = try #require(recorded.first)
        var isUnanswered = false
        if case .unanswered = outcome { isUnanswered = true }
        #expect(isUnanswered, "got \(outcome)")
    }

    /// The distinction has to reach the decision it was made for, or the three cases above are
    /// bookkeeping the product ignores.
    @Test func onlySilenceIsWorthAskingAgain() {
        #expect(RemoteTmuxViewConnection.shouldRetryReconcileQuery(after: .unanswered))
        #expect(!RemoteTmuxViewConnection.shouldRetryReconcileQuery(after: .error(["can't find session: work"])))
        #expect(!RemoteTmuxViewConnection.shouldRetryReconcileQuery(after: .lines([])))
    }
}

/// A raw query's timeout starts when it reaches the front of the command FIFO.
///
/// tmux answers in order, so a query sent behind a long attach cannot be answered until
/// everything ahead of it has been. Timed from its send, the view stream's reconcile query
/// ran out on a host with a couple of thousand windows while tmux was still working through
/// the attach's pane-size requests. Its retry reconnects on timeout, so the stream dropped,
/// queued the same requests again and timed out again, every minute or so.
@MainActor
@Suite struct RemoteTmuxRawQueryQueueTimeoutTests {

    /// A ``RemoteTmuxTimeoutClock`` that only moves when the test advances it.
    ///
    /// Setting and cancelling a timer are synchronous calls into this clock, and a due timer fires
    /// inside ``advance(to:)``, so every count below is exact as soon as the call that changed it
    /// returns. Nothing has to wait for scheduled work to run.
    @MainActor
    private final class ManualTimeoutClock {
        private(set) var now: Duration = .zero
        private var timers: [UUID: (deadline: Duration, fire: @MainActor @Sendable () -> Void)] = [:]

        /// The deadlines of the timers currently set, earliest first.
        var waitingDeadlines: [Duration] { timers.values.map(\.deadline).sorted() }
        /// How many timers were set.
        private(set) var armedTimers = 0
        /// How many timers were cancelled before they fired.
        private(set) var cancelledTimers = 0
        /// How many timers fired because the clock reached their deadline.
        private(set) var firedTimers = 0

        var clock: RemoteTmuxTimeoutClock {
            RemoteTmuxTimeoutClock(now: { self.now }, schedule: { self.schedule($0, $1) })
        }

        /// Moves the clock to `time` and fires every timer due by then, earliest first, including
        /// one a fired timer sets for a deadline already passed.
        func advance(to time: Duration) {
            now = time
            var fired = 0
            while let due = timers.filter({ $0.value.deadline <= time })
                .min(by: { $0.value.deadline < $1.value.deadline }) {
                fired += 1
                guard fired <= 10_000 else {
                    Issue.record("timers kept firing at \(time)")
                    return
                }
                timers.removeValue(forKey: due.key)
                firedTimers += 1
                due.value.fire()
            }
        }

        private func schedule(
            _ deadline: Duration, _ fire: @escaping @MainActor @Sendable () -> Void
        ) -> RemoteTmuxTimeoutTimer {
            let id = UUID()
            armedTimers += 1
            timers[id] = (deadline, fire)
            return RemoteTmuxTimeoutTimer(cancel: { [weak self] in
                guard let self, self.timers.removeValue(forKey: id) != nil else { return }
                self.cancelledTimers += 1
            })
        }
    }

    private func attachedConnection(
        clock: ManualTimeoutClock
    ) -> (connection: RemoteTmuxControlConnection, pipe: Pipe) {
        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "user@host"), sessionName: "work")
        connection.rawQueryTimeoutClock = clock.clock
        let pipe = Pipe()
        let writer = RemoteTmuxControlPipeWriter(
            handle: pipe.fileHandleForWriting,
            label: "remote-tmux-raw-query-timeout-test",
            maxPendingBytes: 1 << 16,
            onFailure: {})
        connection.installStdinWriterForTesting(writer)
        connection.handleMessageForTesting(.enter)
        reply(connection, lines: [])
        // The attach queues its own follow-ups (a window list and the like). Answer them empty
        // so each test starts with nothing ahead of what it sends.
        var replies = 0
        while !connection.pendingCommands.isEmpty, replies < 50 {
            reply(connection, lines: [])
            replies += 1
        }
        return (connection, pipe)
    }

    private func reply(_ connection: RemoteTmuxControlConnection, lines: [String], isError: Bool = false) {
        connection.handleMessageForTesting(.commandResult(commandNumber: 0, lines: lines, isError: isError))
    }

    /// Yields until `condition` holds. The bound only stops a broken build from hanging the
    /// suite; nothing here waits on real time to pass.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    private func isUnanswered(_ outcome: RemoteTmuxRawQueryOutcome) -> Bool {
        if case .unanswered = outcome { return true }
        return false
    }

    @Test func aQueuedQueryOutlastsItsTimeoutWhileTmuxKeepsAnsweringWhatIsAheadOfIt() async {
        let clock = ManualTimeoutClock()
        let (connection, _) = attachedConnection(clock: clock)
        #expect(connection.sendTracked("display-message -p first") { _ in })
        #expect(connection.sendTracked("display-message -p second") { _ in })
        let query = Task { @MainActor in
            await connection.queryOutcomeWithTimeout("list-sessions", timeout: 10, reconnectOnTimeout: true)
        }
        #expect(await eventually { clock.waitingDeadlines == [.seconds(10)] })

        clock.advance(to: .seconds(9))
        reply(connection, lines: ["first"])
        // Past the query's original deadline, but tmux answered one second before it.
        clock.advance(to: .seconds(15))
        #expect(await eventually { clock.waitingDeadlines == [.seconds(19)] },
                "the query did not move its deadline to ten seconds after tmux's last answer")
        #expect(connection.rawQueryCompletions.count == 1, "the query gave up while tmux was still answering")
        #expect(connection.connectionState == .connected)

        reply(connection, lines: ["second"])
        reply(connection, lines: ["cmux-view-1", "work"])
        let outcome = await query.value
        #expect(outcome.lines == ["cmux-view-1", "work"])
        #expect(connection.rawQueryTimeouts.isEmpty)
        #expect(connection.connectionState == .connected)
    }

    /// An answer only records when tmux last spoke; it sets no timer. A thousand answers inside
    /// one timeout period leave the single wait alone, and the query costs one extra wake at the
    /// first deadline, where the timer finds tmux still answering and waits for ten seconds after
    /// its last answer. The query outlasts its timeout and gets its reply.
    @Test func aThousandAnswersInsideOneTimeoutCostAtMostOneExtraWake() async {
        let clock = ManualTimeoutClock()
        let (connection, _) = attachedConnection(clock: clock)
        let ahead = 1_000
        var sent = 0
        for index in 0..<ahead {
            if connection.sendTracked("display-message -p \(index)", completion: { _ in }) { sent += 1 }
        }
        #expect(sent == ahead)
        let query = Task { @MainActor in
            await connection.queryOutcomeWithTimeout("list-sessions", timeout: 10, reconnectOnTimeout: true)
        }
        #expect(await eventually { clock.waitingDeadlines == [.seconds(10)] })

        // tmux answers everything ahead of the query over the next nine seconds.
        for index in 1...ahead {
            clock.advance(to: .milliseconds(9 * index))
            reply(connection, lines: ["\(index)"])
        }
        #expect(clock.waitingDeadlines == [.seconds(10)], "the answers moved the timer")
        #expect(clock.armedTimers == 1, "answers set the timer \(clock.armedTimers - 1) more times")
        #expect(clock.cancelledTimers == 0)
        #expect(clock.firedTimers == 0)

        clock.advance(to: .seconds(10))
        #expect(clock.waitingDeadlines == [.seconds(19)],
                "the timer did not wait for ten seconds after tmux's last answer")
        #expect(clock.firedTimers == 1)
        #expect(clock.armedTimers == 2)
        #expect(connection.rawQueryCompletions.count == 1, "the query gave up while tmux was still answering")
        #expect(connection.connectionState == .connected)

        reply(connection, lines: ["cmux-view-1", "work"])
        let outcome = await query.value
        #expect(outcome.lines == ["cmux-view-1", "work"])
        #expect(connection.connectionState == .connected)
    }

    /// When tmux stops answering, the query times out once, at its deadline, and reconnects.
    @Test func aQuietTmuxGetsExactlyOneTimeoutAtTheDeadline() async {
        let clock = ManualTimeoutClock()
        let (connection, _) = attachedConnection(clock: clock)
        #expect(connection.sendTracked("display-message -p stuck") { _ in })
        let query = Task { @MainActor in
            await connection.queryOutcomeWithTimeout("list-sessions", timeout: 10, reconnectOnTimeout: true)
        }
        #expect(await eventually { clock.waitingDeadlines == [.seconds(10)] })

        clock.advance(to: .milliseconds(9_999))
        #expect(clock.firedTimers == 0)
        #expect(connection.rawQueryCompletions.count == 1, "the query timed out before its deadline")

        clock.advance(to: .seconds(10))
        #expect(connection.rawQueryCompletions.isEmpty, "the query did not time out at its deadline")
        if !connection.rawQueryCompletions.isEmpty { connection.failPendingActivityQueries() }
        #expect(isUnanswered(await query.value))
        #expect(clock.firedTimers == 1)
        #expect(clock.armedTimers == 1)
        #expect(clock.waitingDeadlines.isEmpty)
        #expect(connection.connectionState == .reconnecting)
    }

    /// An answered query takes its timeout with it. With no other query waiting the timer is
    /// cancelled, so an idle connection does not wake at the answered query's deadline.
    @Test func anAnsweredQueryLeavesNoTimerSet() async {
        let clock = ManualTimeoutClock()
        let (connection, _) = attachedConnection(clock: clock)
        let query = Task { @MainActor in
            await connection.queryOutcomeWithTimeout("list-sessions", timeout: 10, reconnectOnTimeout: true)
        }
        #expect(await eventually { clock.waitingDeadlines == [.seconds(10)] })

        clock.advance(to: .seconds(2))
        reply(connection, lines: ["work"])
        #expect((await query.value).lines == ["work"])
        #expect(clock.waitingDeadlines.isEmpty, "the answered query left its timer set")
        #expect(clock.cancelledTimers == 1)

        clock.advance(to: .seconds(30))
        #expect(clock.firedTimers == 0, "the timer woke for a query that was already answered")
        #expect(connection.connectionState == .connected)
    }

    /// When the query with the earliest deadline is answered while another still waits, the timer
    /// moves to the remaining query's deadline instead of waking at the answered one's.
    @Test func answeringTheEarliestQueryMovesTheTimerToTheNextDeadline() async {
        let clock = ManualTimeoutClock()
        let (connection, _) = attachedConnection(clock: clock)
        let first = Task { @MainActor in
            await connection.queryOutcomeWithTimeout("list-sessions", timeout: 10, reconnectOnTimeout: false)
        }
        #expect(await eventually { clock.waitingDeadlines == [.seconds(10)] })
        let second = Task { @MainActor in
            await connection.queryOutcomeWithTimeout("list-windows", timeout: 30, reconnectOnTimeout: true)
        }
        #expect(await eventually { connection.rawQueryCompletions.count == 2 })
        #expect(clock.waitingDeadlines == [.seconds(10)])

        clock.advance(to: .seconds(4))
        reply(connection, lines: ["work"])
        #expect((await first.value).lines == ["work"])
        #expect(clock.waitingDeadlines == [.seconds(34)],
                "the timer did not move to thirty seconds after the answer")

        clock.advance(to: .seconds(10))
        #expect(clock.firedTimers == 0, "the timer woke at the answered query's deadline")
        #expect(connection.rawQueryCompletions.count == 1)

        clock.advance(to: .seconds(34))
        #expect(isUnanswered(await second.value))
        #expect(clock.firedTimers == 1)
        #expect(connection.connectionState == .reconnecting)
    }

    @Test func everyAnswerFromTmuxIsRecordedAsProgressIncludingTheAttachs() {
        let clock = ManualTimeoutClock()
        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "user@host"), sessionName: "work")
        connection.rawQueryTimeoutClock = clock.clock
        let pipe = Pipe()
        connection.installStdinWriterForTesting(RemoteTmuxControlPipeWriter(
            handle: pipe.fileHandleForWriting, label: "remote-tmux-raw-query-progress-test",
            maxPendingBytes: 1 << 16, onFailure: {}))
        connection.handleMessageForTesting(.enter)
        #expect(connection.lastCommandReplyAt == nil)

        clock.advance(to: .seconds(3))
        reply(connection, lines: [])
        #expect(connection.lastCommandReplyAt == .seconds(3), "the attach reply was not recorded")

        clock.advance(to: .seconds(7))
        reply(connection, lines: [])
        #expect(connection.lastCommandReplyAt == .seconds(7))
    }

    @Test func aQueryBehindACommandTmuxNeverAnswersStillTimesOutAndReconnects() async {
        let clock = ManualTimeoutClock()
        let (connection, _) = attachedConnection(clock: clock)
        #expect(connection.sendTracked("display-message -p stuck") { _ in })
        let query = Task { @MainActor in
            await connection.queryOutcomeWithTimeout("list-sessions", timeout: 15, reconnectOnTimeout: true)
        }
        #expect(await eventually { clock.waitingDeadlines == [.seconds(15)] })

        clock.advance(to: .seconds(15))
        let settled = await eventually { connection.rawQueryCompletions.isEmpty }
        #expect(settled, "the query outlived its timeout behind a command that was never answered")
        if !settled { connection.failPendingActivityQueries() }
        #expect(isUnanswered(await query.value))
        #expect(connection.connectionState == .reconnecting)
        #expect(connection.rawQueryTimeouts.isEmpty)
    }

    @Test func aRetryQueuedBehindATimedOutQueryStillReconnects() async {
        let clock = ManualTimeoutClock()
        let (connection, _) = attachedConnection(clock: clock)
        // The first attempt gives up without reconnecting but keeps its place in tmux's queue.
        let first = Task { @MainActor in
            await connection.queryOutcomeWithTimeout("list-windows", timeout: 15, reconnectOnTimeout: false)
        }
        #expect(await eventually { clock.waitingDeadlines == [.seconds(15)] })
        clock.advance(to: .seconds(15))
        #expect(isUnanswered(await first.value))
        #expect(connection.connectionState == .connected)

        let retry = Task { @MainActor in
            await connection.queryOutcomeWithTimeout("list-windows", timeout: 30, reconnectOnTimeout: true)
        }
        #expect(await eventually { clock.waitingDeadlines == [.seconds(45)] })
        clock.advance(to: .seconds(45))
        let settled = await eventually { connection.rawQueryCompletions.isEmpty }
        #expect(settled, "the retry never timed out behind the first attempt's unanswered slot")
        if !settled { connection.failPendingActivityQueries() }
        #expect(isUnanswered(await retry.value))
        #expect(connection.connectionState == .reconnecting)
    }

    @Test func theDeadlineCountsFromTheLaterOfTheSendAndTmuxsLastAnswer() {
        let timeout = Duration.seconds(15)
        #expect(RemoteTmuxControlConnection.rawQueryDeadline(
            sentAt: .seconds(100), lastReplyAt: nil, timeout: timeout) == .seconds(115))
        #expect(RemoteTmuxControlConnection.rawQueryDeadline(
            sentAt: .seconds(100), lastReplyAt: .seconds(40), timeout: timeout) == .seconds(115))
        #expect(RemoteTmuxControlConnection.rawQueryDeadline(
            sentAt: .seconds(100), lastReplyAt: .seconds(140), timeout: timeout) == .seconds(155))
    }

    @Test func aQueryAtTheFrontStillTimesOutAndReconnects() async {
        let clock = ManualTimeoutClock()
        let (connection, _) = attachedConnection(clock: clock)
        let query = Task { @MainActor in
            await connection.queryOutcomeWithTimeout("list-sessions", timeout: 15, reconnectOnTimeout: true)
        }
        #expect(await eventually { clock.waitingDeadlines == [.seconds(15)] })
        clock.advance(to: .seconds(15))
        #expect(isUnanswered(await query.value))
        #expect(connection.connectionState == .reconnecting)
        #expect(connection.rawQueryCompletions.isEmpty)
        #expect(connection.rawQueryTimeouts.isEmpty)
    }

    @Test func aStreamResetSettlesAQueuedQueryAndStopsItsTimeout() async {
        let clock = ManualTimeoutClock()
        let (connection, _) = attachedConnection(clock: clock)
        #expect(connection.sendTracked("display-message -p earlier") { _ in })
        let query = Task { @MainActor in
            await connection.queryOutcomeWithTimeout("list-sessions", timeout: 30, reconnectOnTimeout: true)
        }
        #expect(await eventually { clock.waitingDeadlines == [.seconds(30)] })
        connection.failPendingActivityQueries()
        #expect(isUnanswered(await query.value))
        #expect(connection.rawQueryCompletions.isEmpty)
        #expect(connection.rawQueryTimeouts.isEmpty)
        #expect(await eventually { clock.waitingDeadlines.isEmpty }, "the reset left the query's timeout waiting")
    }

    @Test func aQuerySkippedByAnEarlierFailureInItsLineIsSettled() {
        let (connection, _) = attachedConnection(clock: ManualTimeoutClock())
        var recorded: [RemoteTmuxRawQueryOutcome] = []
        let token = UUID()
        connection.rawQueryCompletions[token] = { recorded.append($0) }
        connection.rawQueryTimeouts[token] = RemoteTmuxRawQueryTimeout(
            sentAt: .zero, window: .seconds(30), reconnectOnTimeout: false)
        #expect(connection.sendCommandQueueInternal(
            ["display-message -p first", "list-sessions"], kinds: [.other, .rawQuery(token)]))

        reply(connection, lines: ["unknown command: nope"], isError: true)

        #expect(recorded.count == 1, "the skipped query was left waiting for a reply tmux will never send")
        if case let .error(lines)? = recorded.first {
            #expect(lines == ["unknown command: nope"])
        } else {
            Issue.record("expected the earlier command's error, got \(String(describing: recorded.first))")
        }
        #expect(connection.rawQueryTimeouts[token] == nil, "the skipped query's timeout was left waiting")
    }
}
