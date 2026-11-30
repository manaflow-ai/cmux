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

    private func attachedConnection() -> (connection: RemoteTmuxControlConnection, pipe: Pipe) {
        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "user@host"), sessionName: "work")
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

    /// Waits, up to a generous deadline, for `condition` to hold. The query registers itself
    /// when its task first runs on the main actor.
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

    @Test func aQueuedQueryOutlastsItsTimeoutWhileTmuxKeepsAnsweringWhatIsAheadOfIt() async throws {
        let (connection, _) = attachedConnection()
        #expect(connection.sendTracked("display-message -p earlier") { _ in })
        let query = Task { @MainActor in
            await connection.queryOutcomeWithTimeout("list-sessions", timeout: 0.1, reconnectOnTimeout: true)
        }
        #expect(await eventually { connection.rawQueryTimeoutTasks.count == 1 })
        // Stands in for tmux answering a command ahead of the query on every check, without
        // racing a real reply loop against the timer.
        connection.lastCommandReplyAt = .now + .seconds(60)
        try await Task.sleep(for: .seconds(1))
        #expect(connection.rawQueryCompletions.count == 1, "the query gave up while tmux was still answering")
        #expect(connection.connectionState == .connected)

        reply(connection, lines: ["earlier"])
        reply(connection, lines: ["cmux-view-1", "work"])
        let outcome = await query.value
        #expect(outcome.lines == ["cmux-view-1", "work"])
        #expect(connection.rawQueryTimeoutTasks.isEmpty)
        #expect(connection.connectionState == .connected)
    }

    @Test func everyAnswerFromTmuxIsRecordedAsProgressIncludingTheAttachs() {
        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "user@host"), sessionName: "work")
        let pipe = Pipe()
        connection.installStdinWriterForTesting(RemoteTmuxControlPipeWriter(
            handle: pipe.fileHandleForWriting, label: "remote-tmux-raw-query-progress-test",
            maxPendingBytes: 1 << 16, onFailure: {}))
        connection.handleMessageForTesting(.enter)
        #expect(connection.lastCommandReplyAt == nil)
        let beforeAttach = ContinuousClock.now
        reply(connection, lines: [])
        #expect((connection.lastCommandReplyAt ?? beforeAttach - .seconds(1)) >= beforeAttach,
                "the attach reply was not recorded")

        connection.lastCommandReplyAt = nil
        #expect(connection.sendTracked("display-message -p later") { _ in })
        let beforeReply = ContinuousClock.now
        reply(connection, lines: ["later"])
        #expect((connection.lastCommandReplyAt ?? beforeReply - .seconds(1)) >= beforeReply)
    }

    @Test func aQueryBehindACommandTmuxNeverAnswersStillTimesOutAndReconnects() async {
        let (connection, _) = attachedConnection()
        #expect(connection.sendTracked("display-message -p stuck") { _ in })
        let query = Task { @MainActor in
            await connection.queryOutcomeWithTimeout("list-sessions", timeout: 0.2, reconnectOnTimeout: true)
        }
        #expect(await eventually { connection.rawQueryCompletions.count == 1 })
        let settled = await eventually { connection.rawQueryCompletions.isEmpty && connection.rawQueryTimeoutTasks.isEmpty }
        #expect(settled, "the query waited past its timeout behind a command that was never answered")
        if !settled { connection.failPendingActivityQueries() }
        #expect(isUnanswered(await query.value))
        #expect(connection.connectionState == .reconnecting)
    }

    @Test func aRetryQueuedBehindATimedOutQueryStillReconnects() async {
        let (connection, _) = attachedConnection()
        // The first attempt gives up without reconnecting but keeps its place in tmux's queue.
        let first = await connection.queryOutcomeWithTimeout("list-windows", timeout: 0.1, reconnectOnTimeout: false)
        #expect(isUnanswered(first))
        #expect(connection.connectionState == .connected)

        let retry = Task { @MainActor in
            await connection.queryOutcomeWithTimeout("list-windows", timeout: 0.2, reconnectOnTimeout: true)
        }
        #expect(await eventually { connection.rawQueryCompletions.count == 1 })
        let settled = await eventually { connection.rawQueryCompletions.isEmpty && connection.rawQueryTimeoutTasks.isEmpty }
        #expect(settled, "the retry never timed out behind the first attempt's unanswered slot")
        if !settled { connection.failPendingActivityQueries() }
        #expect(isUnanswered(await retry.value))
        #expect(connection.connectionState == .reconnecting)
    }

    @Test func theDeadlineCountsFromTheLaterOfTheSendAndTmuxsLastAnswer() {
        let sent = ContinuousClock.now
        let timeout = Duration.seconds(15)
        #expect(RemoteTmuxControlConnection.rawQueryDeadline(sentAt: sent, lastReplyAt: nil, timeout: timeout)
            == sent + timeout)
        #expect(RemoteTmuxControlConnection.rawQueryDeadline(
            sentAt: sent, lastReplyAt: sent - .seconds(60), timeout: timeout) == sent + timeout)
        #expect(RemoteTmuxControlConnection.rawQueryDeadline(
            sentAt: sent, lastReplyAt: sent + .seconds(40), timeout: timeout) == sent + .seconds(55))
    }

    @Test func aQueryAtTheFrontStillTimesOutAndReconnects() async {
        let (connection, _) = attachedConnection()
        let outcome = await connection.queryOutcomeWithTimeout(
            "list-sessions", timeout: 0.05, reconnectOnTimeout: true)
        var isUnanswered = false
        if case .unanswered = outcome { isUnanswered = true }
        #expect(isUnanswered, "got \(outcome)")
        #expect(connection.connectionState == .reconnecting)
        #expect(connection.rawQueryCompletions.isEmpty)
        #expect(connection.rawQueryTimeoutTasks.isEmpty)
    }

    @Test func aStreamResetSettlesAQueuedQueryAndStopsItsTimeout() async {
        let (connection, _) = attachedConnection()
        #expect(connection.sendTracked("display-message -p earlier") { _ in })
        let query = Task { @MainActor in
            await connection.queryOutcomeWithTimeout("list-sessions", timeout: 30, reconnectOnTimeout: true)
        }
        #expect(await eventually { connection.rawQueryTimeoutTasks.count == 1 })
        connection.failPendingActivityQueries()
        #expect(isUnanswered(await query.value))
        #expect(connection.rawQueryCompletions.isEmpty)
        #expect(connection.rawQueryTimeoutTasks.isEmpty)
    }

    @Test func aQuerySkippedByAnEarlierFailureInItsLineIsSettled() {
        let (connection, _) = attachedConnection()
        var recorded: [RemoteTmuxRawQueryOutcome] = []
        let token = UUID()
        connection.rawQueryCompletions[token] = { recorded.append($0) }
        let timer = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        connection.rawQueryTimeoutTasks[token] = timer
        #expect(connection.sendCommandQueueInternal(
            ["display-message -p first", "list-sessions"], kinds: [.other, .rawQuery(token)]))

        reply(connection, lines: ["unknown command: nope"], isError: true)

        #expect(recorded.count == 1, "the skipped query was left waiting for a reply tmux will never send")
        if case let .error(lines)? = recorded.first {
            #expect(lines == ["unknown command: nope"])
        } else {
            Issue.record("expected the earlier command's error, got \(String(describing: recorded.first))")
        }
        #expect(timer.isCancelled, "the skipped query's timeout was left running")
        #expect(connection.rawQueryTimeoutTasks[token] == nil)
    }
}
