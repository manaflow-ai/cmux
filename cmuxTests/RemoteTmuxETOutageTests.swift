import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// A network outage under a mirrored host, seen from the control stream.
///
/// While the network is down nothing comes back from tmux, so a query that was in flight when it
/// dropped goes unanswered. What cmux should do about that depends on the transport. An ssh client
/// is useless once its TCP connection is gone, and only a new one brings the mirror back. An et
/// client keeps retrying by itself, resumes the same session when the network returns, and
/// replays what it missed, while a new et client is a new login, which behind a broker that wants
/// a security-key tap means another tap. So over et, silence is waited out and the process is left
/// alone; over ssh the stream is replaced, as before.
///
/// These cases drive the real view coordinator and control connection. The far end is a scripted
/// tmux server that can stop answering and later answer everything it was sent, in order, which is
/// what an et client does once it reconnects. Time is a clock the test moves by hand, so a
/// ten-minute outage costs nothing.
@MainActor
@Suite struct RemoteTmuxETOutageTests {
    /// The reconcile's two list queries time out at 15 and then 30 seconds, and the second one asks
    /// for a reconnect. Over et that must not replace the stream: the network is down, et is
    /// already reconnecting, and a replacement would need a fresh login once the network is back.
    /// When the network returns, the stream that was kept carries on, and a window made during the
    /// outage shows up.
    @Test func etStreamWaitsOutAnOutageAndCatchesUpWhenItEnds() async {
        let host = OutageViewHost(transport: .et)
        defer { host.close() }
        await host.connect()
        #expect(host.view.workspaces.map(\.windowIds) == [["@1"]])
        let generation = host.connection.processGeneration

        // A window is created, its notification arrives, and the network drops before the
        // reconcile it starts gets any answer.
        host.sessions[0].windowIds.append("@7")
        host.goSilent()
        host.feed("%sessions-changed\n")
        await host.runQueryTimeouts()

        #expect(
            host.connection.connectionState == .connected,
            "an et stream that stopped answering was torn down; its replacement needs a new login"
        )
        #expect(
            host.connection.processGeneration == generation,
            "the et client was replaced while it was still reconnecting on its own"
        )
        let pendingAfterTimeouts = host.connection.pendingCommandKindsForTesting.count

        // Ten more minutes of silence. Nothing is sent and nothing is replaced in that time.
        host.clock.advance(by: 600)
        #expect(host.connection.connectionState == .connected)
        #expect(host.connection.processGeneration == generation)
        #expect(
            host.connection.pendingCommandKindsForTesting.count == pendingAfterTimeouts,
            "commands kept piling up while the stream was silent"
        )

        // et reconnects: everything sent during the outage is answered, in order.
        host.resume()
        await host.settle(until: { host.view.workspaces.map(\.windowIds) == [["@1", "@7"]] })

        #expect(host.connection.connectionState == .connected)
        #expect(host.connection.processGeneration == generation)
        #expect(
            host.linkedIntoView == ["@1", "@7"],
            "the window created during the outage must be linked once the stream answers again"
        )
        #expect(
            host.view.workspaces.map(\.windowIds) == [["@1", "@7"]],
            "the window created during the outage must surface as a tab"
        )
    }

    /// A query that timed out while et was reconnecting still holds its place in line. Its late
    /// answer is consumed by that place, so the query sent after it gets its own answer rather than
    /// the stale one.
    @Test func etQueryAfterAnUnansweredOneGetsItsOwnReply() async {
        let host = OutageViewHost(transport: .et)
        defer { host.close() }
        await host.connect()
        let generation = host.connection.processGeneration
        host.goSilent()

        let first = OutcomeBox()
        Task { @MainActor in
            first.outcome = await host.connection.queryOutcomeWithTimeout(
                "display-message -p first", timeout: 30, reconnectOnTimeout: true)
        }
        await host.clock.waitForSleepers(1)
        host.clock.advance(by: 30)
        #expect(await first.waitForOutcome(), "a timed-out query must still report back to its caller")
        #expect(first.isUnanswered)
        #expect(host.connection.connectionState == .connected)

        let second = OutcomeBox()
        Task { @MainActor in
            second.outcome = await host.connection.queryOutcomeWithTimeout(
                "display-message -p second", timeout: 30, reconnectOnTimeout: true)
        }
        await host.clock.waitForSleepers(1)

        host.resume()
        await host.settle(until: { second.outcome != nil })

        #expect(second.outcome?.lines == ["reply to display-message -p second"])
        #expect(host.connection.pendingCommandKindsForTesting.isEmpty)
        #expect(host.connection.processGeneration == generation)
    }

    /// Closing a mirrored pane first asks tmux whether something is running in it, and decides on
    /// the cached answer when the link is down. When the stream was torn down on the first
    /// unanswered timeout, that teardown answered the question. An et stream is now kept through
    /// the outage, so the question needs its own answer: once the stream stops answering, a
    /// pending one falls back to the cache, a new one falls back at once, and the late reply is
    /// consumed in its place in line without reaching anyone.
    @Test func etPaneActivityQueryFallsBackToCacheWhenTheStreamStopsAnswering() async {
        let host = OutageViewHost(transport: .et)
        defer { host.close() }
        await host.connect()
        let generation = host.connection.processGeneration
        host.goSilent()

        // A pane close is waiting on its activity query when the network drops.
        let inFlight = ActivityBox()
        host.connection.queryPaneActivity(paneId: 5) { inFlight.record($0) }

        // A query that asks to reconnect on timeout goes unanswered: the stream has stopped
        // answering.
        let probe = OutcomeBox()
        Task { @MainActor in
            probe.outcome = await host.connection.queryOutcomeWithTimeout(
                "display-message -p probe", timeout: 30, reconnectOnTimeout: true)
        }
        await host.clock.waitForSleepers(1)
        host.clock.advance(by: 30)
        #expect(await probe.waitForOutcome())
        #expect(host.connection.connectionState == .connected)
        #expect(host.connection.processGeneration == generation)

        #expect(
            await inFlight.waitForResult(),
            "a pane close waited on its activity query after the stream stopped answering"
        )
        #expect(inFlight.fellBackToCache, "got \(inFlight.results)")

        // A pane closed while the stream is still silent decides on the cache without waiting.
        let duringOutage = ActivityBox()
        host.connection.queryPaneActivity(paneId: 5) { duringOutage.record($0) }
        #expect(
            await duringOutage.waitForResult(),
            "a pane close during the outage waited on a stream that is not answering"
        )
        #expect(duringOutage.fellBackToCache, "got \(duringOutage.results)")

        // et reconnects and everything sent is answered, in order. The late reply to the first
        // activity query is consumed in that query's place, so the query after it gets its own.
        host.resume()
        let after = OutcomeBox()
        Task { @MainActor in
            after.outcome = await host.connection.queryOutcomeWithTimeout(
                "display-message -p after", timeout: 30)
        }
        await host.settle(until: { after.outcome != nil })
        #expect(after.outcome?.lines == ["reply to display-message -p after"])
        #expect(inFlight.results.count == 1, "the late reply reached a query that had already fallen back")

        // With the stream answering again, a pane close asks tmux.
        let live = ActivityBox()
        host.connection.queryPaneActivity(paneId: 5) { live.record($0) }
        await host.settle(until: { !live.results.isEmpty })
        #expect(live.results == [[5: RemoteTmuxPaneForegroundState(rawValue: "0|vim")]])
        #expect(host.connection.connectionState == .connected)
        #expect(host.connection.processGeneration == generation)
    }

    /// ssh cannot resume a dropped connection, so a reconcile that goes unanswered still replaces
    /// the stream.
    @Test func sshStreamIsStillReplacedWhenItStopsAnswering() async {
        let host = OutageViewHost(transport: .ssh)
        defer { host.close() }
        await host.connect()
        let generation = host.connection.processGeneration

        host.goSilent()
        host.feed("%sessions-changed\n")
        await host.runQueryTimeouts()

        #expect(
            host.connection.connectionState == .reconnecting,
            "an ssh stream that stopped answering must be replaced"
        )
        #expect(host.connection.processGeneration != generation)
    }
}

/// How long a wait in these tests may take before it counts as a failure. It bounds only the
/// failure path: every wait returns the moment its condition holds, so load can make a pass slower
/// but cannot turn it into a failure.
private let failureDeadlineSeconds = 10

/// Waiters on conditions the test can name, each resumed by the code that changes the state.
///
/// The owner calls ``recheck()`` after every change, and a waiter resumes as soon as its
/// condition holds.
@MainActor
private final class ConditionWaiters {
    private struct Waiter {
        let condition: () -> Bool
        let continuation: CheckedContinuation<Bool, Never>
    }

    private var waiters: [UUID: Waiter] = [:]

    /// Returns true once `condition` holds, or false if it still does not at the deadline.
    func wait(for condition: @escaping () -> Bool) async -> Bool {
        if condition() { return true }
        let id = UUID()
        let deadline = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(failureDeadlineSeconds))
            self?.finish(id, met: false)
        }
        defer { deadline.cancel() }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            waiters[id] = Waiter(condition: condition, continuation: continuation)
        }
    }

    func recheck() {
        for (id, waiter) in waiters where waiter.condition() { finish(id, met: true) }
    }

    private func finish(_ id: UUID, met: Bool) {
        waiters.removeValue(forKey: id)?.continuation.resume(returning: met)
    }
}

/// Checks `condition` between main-actor turns until it holds or the failure deadline passes,
/// running `step` before each check. For state that announces no change of its own, such as
/// the view's reconcile flag.
@MainActor
private func poll(until condition: () -> Bool, step: () -> Void = {}) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(failureDeadlineSeconds)
    while true {
        step()
        if condition() { return true }
        if ContinuousClock.now >= deadline { return false }
        await Task { @MainActor in }.value
    }
}

/// Holds what a query reported, written from the task awaiting it.
@MainActor
private final class OutcomeBox {
    private let changes = ConditionWaiters()

    var outcome: RemoteTmuxRawQueryOutcome? {
        didSet { changes.recheck() }
    }

    var isUnanswered: Bool {
        if case .unanswered = outcome { return true }
        return false
    }

    /// Waits for the query to report. False if it had not by the deadline.
    func waitForOutcome() async -> Bool {
        await changes.wait { [unowned self] in outcome != nil }
    }
}

/// Holds every answer an activity query's completion was called with.
@MainActor
private final class ActivityBox {
    private let changes = ConditionWaiters()
    private(set) var results: [[Int: RemoteTmuxPaneForegroundState]?] = []

    /// Called once, with nil, when the query fell back to the cached state.
    var fellBackToCache: Bool { results.count == 1 && results[0] == nil }

    func record(_ states: [Int: RemoteTmuxPaneForegroundState]?) {
        results.append(states)
        changes.recheck()
    }

    /// Waits for the completion to be called. False if it had not been by the deadline.
    func waitForResult() async -> Bool {
        await changes.wait { [unowned self] in !results.isEmpty }
    }
}

/// A clock for raw-query timeouts that only moves when the test says so.
@MainActor
private final class ManualTimeoutClock {
    private struct Sleeper {
        let id: UUID
        let deadline: Double
        let continuation: CheckedContinuation<Void, Never>
    }

    private var now: Double = 0
    private var sleepers: [Sleeper] = []
    private let registrations = ConditionWaiters()

    func sleep(seconds: Double) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled {
                    continuation.resume()
                    return
                }
                sleepers.append(Sleeper(id: id, deadline: now + seconds, continuation: continuation))
                registrations.recheck()
            }
        } onCancel: {
            Task { @MainActor in self.wake(id) }
        }
    }

    /// Moves time forward and wakes every timeout that is now due. The woken timeouts run on the
    /// main actor after this returns, so a caller waits for what it needs next: the query's
    /// outcome, the next timeout being armed, or the reconcile giving up.
    func advance(by seconds: Double) {
        now += seconds
        let due = sleepers.filter { $0.deadline <= now }
        sleepers.removeAll { $0.deadline <= now }
        for sleeper in due { sleeper.continuation.resume() }
    }

    /// Waits until at least `count` timeouts are armed. A query arms its timeout from a task of its
    /// own, so the timer exists some main-actor turns after the send; each one that arms wakes
    /// this wait.
    func waitForSleepers(_ count: Int) async {
        let armed = await registrations.wait { [unowned self] in sleepers.count >= count }
        if !armed {
            Issue.record("expected \(count) armed timeouts, found \(sleepers.count)")
        }
    }

    func releaseAll() {
        let all = sleepers
        sleepers.removeAll()
        for sleeper in all { sleeper.continuation.resume() }
    }

    private func wake(_ id: UUID) {
        guard let index = sleepers.firstIndex(where: { $0.id == id }) else { return }
        sleepers.remove(at: index).continuation.resume()
    }
}

/// A scripted tmux server behind a view coordinator's control stream, which can stop answering.
///
/// Modeled on the view tests' scripted host. Commands the connection writes are read back from its
/// stdin pipe and answered from a small model of the server, so the coordinator's real reconcile
/// runs end to end. Answers go in as bytes through the connection's own `ingest`, which is where
/// the transport's output enters in the product.
@MainActor
private final class OutageViewHost {
    enum Transport {
        /// The shipped et profile, pointed at a client that cannot be launched, so a reconnect the
        /// product should not make throws instead of spawning anything.
        case et
        /// ssh's argv and flags with an executable that cannot be launched, for the same reason.
        case ssh
    }

    struct Session {
        var name: String
        var id: Int
        var windowIds: [String]
    }

    let view: RemoteTmuxViewConnection
    let connection: RemoteTmuxControlConnection
    let clock = ManualTimeoutClock()
    var sessions: [Session] = [.init(name: "work", id: 1, windowIds: ["@1"])]
    private(set) var linkedIntoView: [String] = ["@1"]
    private(set) var sentCommands: [String] = []

    private let ownerId = "et-outage-test-owner"
    private let viewSessionId = 99
    private let placeholderWindowId = "@0"
    private let pipe = Pipe()
    private let writer: RemoteTmuxControlPipeWriter
    private var unreadBytes: [UInt8] = []
    private var answeredCount = 0
    private var blockNumber = 1
    private var silent = false
    private var observerToken: RemoteTmuxControlConnection.ObserverToken?

    init(transport: Transport) {
        let host = RemoteTmuxHost(destination: "user@et-outage-test.invalid")
        view = RemoteTmuxViewConnection(host: host, ownerId: ownerId)
        let profile: RemoteTmuxTransportProfile
        switch transport {
        case .et:
            profile = RemoteTmuxETTransportProfile(
                port: 2039, executable: "/nonexistent/cmux-et-outage-test-client")
        case .ssh:
            profile = UnlaunchableSSHProfile()
        }
        connection = RemoteTmuxControlConnection(
            host: host, sessionName: view.view.sessionName, transportProfile: profile)
        connection.isSharedViewStream = true
        writer = RemoteTmuxControlPipeWriter(
            handle: pipe.fileHandleForWriting,
            label: "remote-tmux-et-outage-test",
            maxPendingBytes: 1 << 20,
            onFailure: {}
        )
        connection.installStdinWriterForTesting(writer)
        let clock = clock
        connection.rawQueryTimeoutWait = { seconds in await clock.sleep(seconds: seconds) }
        view.connection = connection
        // The same wiring `RemoteTmuxViewConnection.start()` installs on the stream it opens.
        observerToken = connection.addObserver(
            onTopologyChanged: { [weak view] in view?.requestReconcile() },
            onConnectionStateChanged: { [weak view] state in
                if state == .connected { view?.requestReconcile() }
            }
        )
    }

    /// Enters control mode, drains the attach block, and lets the first reconcile publish the
    /// session.
    func connect() async {
        feed("\u{1b}P1000p%begin 1 1 0\n%end 1 1 0\n")
        await settle(until: { [unowned self] in !view.workspaces.isEmpty })
    }

    func feed(_ text: String) {
        connection.ingest(Data(text.utf8))
    }

    /// The network drops: commands still reach the transport, and nothing comes back.
    func goSilent() { silent = true }

    /// The network returns, and the transport delivers everything owed, in order.
    func resume() { silent = false }

    /// Lets the reconcile's first query time out after 15 seconds and its retry after 30, then
    /// waits for the reconcile to give up. The retry's timeout decides what happens to the stream
    /// before it reports back, so the stream's fate is settled once the reconcile has ended.
    func runQueryTimeouts() async {
        await clock.waitForSleepers(1)
        clock.advance(by: 15)
        await clock.waitForSleepers(1)
        clock.advance(by: 30)
        let gaveUp = await poll(until: { [unowned self] in !view.isReconciling })
        if !gaveUp {
            Issue.record("the reconcile was still running after both of its queries timed out")
        }
    }

    /// Answers queued commands until `condition` holds and the view is quiet: no command waiting
    /// for a reply and no reconcile running or queued.
    ///
    /// The condition names the state the caller is waiting for. Quiet alone is not enough,
    /// because a reconcile that has been asked for runs from a task of its own and is not counted
    /// as running until that task starts.
    func settle(until condition: () -> Bool) async {
        let settled = await poll(until: { isQuiet && condition() }, step: answerPendingCommands)
        if !settled {
            let pending = connection.pendingCommandKindsForTesting
            Issue.record("the view never settled: pending=\(pending) reconciling=\(view.isReconciling)")
        }
    }

    private var isQuiet: Bool {
        connection.pendingCommandKindsForTesting.isEmpty && !view.isReconciling
    }

    func close() {
        clock.releaseAll()
        if let observerToken { connection.removeObserver(observerToken) }
        view.stop()
        connection.stop()
        writer.close()
        try? pipe.fileHandleForReading.close()
    }

    private func answerPendingCommands() {
        guard !silent else { return }
        while !connection.pendingCommandKindsForTesting.isEmpty {
            readSentCommands(atLeast: answeredCount + connection.pendingCommandKindsForTesting.count)
            guard answeredCount < sentCommands.count else {
                Issue.record("a queued command was never written: \(connection.pendingCommandKindsForTesting)")
                return
            }
            let command = sentCommands[answeredCount]
            answeredCount += 1
            blockNumber += 1
            let body = reply(to: command).map { $0 + "\n" }.joined()
            feed("%begin 1 \(blockNumber) 1\n\(body)%end 1 \(blockNumber) 1\n")
        }
    }

    private func readSentCommands(atLeast count: Int) {
        while sentCommands.count < count {
            let chunk = pipe.fileHandleForReading.availableData
            guard !chunk.isEmpty else { return }
            unreadBytes.append(contentsOf: chunk)
            while let newline = unreadBytes.firstIndex(of: 0x0a) {
                let line = String(decoding: unreadBytes[..<newline], as: UTF8.self)
                unreadBytes.removeSubrange(...newline)
                sentCommands.append(contentsOf: line.components(separatedBy: " ; "))
            }
        }
    }

    private func reply(to command: String) -> [String] {
        let viewName = view.view.sessionName
        if command.hasPrefix("display-message -p -t %") {
            // A pane activity query: every pane is running vim on the primary screen.
            let target = command.split(separator: " ")[3]
            return ["\(target)|0|vim"]
        }
        if command.hasPrefix("display-message -p ") {
            return ["reply to \(command)"]
        }
        if command.hasPrefix("list-sessions") {
            return ["1:\(ownerId):\(RemoteTmuxViewSession.formatVersion):\(viewName)"]
                + sessions.map { ":::\($0.name)" }
        }
        if command.hasPrefix("list-windows -a") {
            var rows: [String] = []
            for session in sessions {
                for (index, windowId) in session.windowIds.enumerated() {
                    rows.append("$\(session.id):\(windowId):\(index):\(index == 0 ? 1 : 0):\(session.name)")
                }
            }
            rows.append("$\(viewSessionId):\(placeholderWindowId):0:1:\(viewName)")
            for (offset, windowId) in linkedIntoView.enumerated() {
                rows.append("$\(viewSessionId):\(windowId):\(offset + 1):0:\(viewName)")
            }
            return rows
        }
        if command.hasPrefix("list-windows -t") {
            return ["\(placeholderWindowId) 0"] + linkedIntoView.map { "\($0) 1" }
        }
        if command.hasPrefix("link-window") {
            let tokens = command.split(separator: " ").map(String.init)
            if let flag = tokens.firstIndex(of: "-s"), flag + 1 < tokens.count,
               !linkedIntoView.contains(tokens[flag + 1]) {
                linkedIntoView.append(tokens[flag + 1])
            }
        }
        return []
    }
}

/// ssh's argv and behavior flags, with an executable that cannot be launched.
private struct UnlaunchableSSHProfile: RemoteTmuxTransportProfile {
    private let ssh = RemoteTmuxSSHTransportProfile()

    func executablePath() -> String { "/nonexistent/cmux-et-outage-test-ssh" }

    func controlStreamArgv(
        host: RemoteTmuxHost, sessionName: String, mode: RemoteTmuxControlAttachMode
    ) -> [String] {
        ssh.controlStreamArgv(host: host, sessionName: sessionName, mode: mode)
    }

    func oneShotArgv(host: RemoteTmuxHost, remoteCommand: String) -> [String] {
        ssh.oneShotArgv(host: host, remoteCommand: remoteCommand)
    }

    var requiresPseudoTerminal: Bool { ssh.requiresPseudoTerminal }
    var remoteHalfSurvivesLocalExit: Bool { ssh.remoteHalfSurvivesLocalExit }
}
