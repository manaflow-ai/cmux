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
        await host.clock.advance(by: 600)
        #expect(host.connection.connectionState == .connected)
        #expect(host.connection.processGeneration == generation)
        #expect(
            host.connection.pendingCommandKindsForTesting.count == pendingAfterTimeouts,
            "commands kept piling up while the stream was silent"
        )

        // et reconnects: everything sent during the outage is answered, in order.
        host.resume()
        await host.settle()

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
        await host.clock.advance(by: 30)
        #expect(first.isUnanswered, "a timed-out query must still report back to its caller")
        #expect(host.connection.connectionState == .connected)

        let second = OutcomeBox()
        Task { @MainActor in
            second.outcome = await host.connection.queryOutcomeWithTimeout(
                "display-message -p second", timeout: 30, reconnectOnTimeout: true)
        }
        await host.clock.waitForSleepers(1)

        host.resume()
        await host.settle()

        #expect(second.outcome?.lines == ["reply to display-message -p second"])
        #expect(host.connection.pendingCommandKindsForTesting.isEmpty)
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

/// Holds what a query reported, written from the task awaiting it.
@MainActor
private final class OutcomeBox {
    var outcome: RemoteTmuxRawQueryOutcome?

    var isUnanswered: Bool {
        if case .unanswered = outcome { return true }
        return false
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

    var sleeperCount: Int { sleepers.count }

    func sleep(seconds: Double) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled {
                    continuation.resume()
                    return
                }
                sleepers.append(Sleeper(id: id, deadline: now + seconds, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor in self.wake(id) }
        }
    }

    /// Moves time forward and lets every task woken by it run until the main actor is idle again.
    func advance(by seconds: Double) async {
        now += seconds
        let due = sleepers.filter { $0.deadline <= now }
        sleepers.removeAll { $0.deadline <= now }
        for sleeper in due { sleeper.continuation.resume() }
        await drainMainActor()
    }

    /// Waits until at least `count` timeouts are armed. A query arms its timeout from a task of its
    /// own, so the timer exists a few main-actor turns after the send.
    func waitForSleepers(_ count: Int) async {
        for _ in 0..<200 where sleepers.count < count {
            await Task { @MainActor in }.value
        }
        if sleepers.count < count {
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

    private func drainMainActor() async {
        for _ in 0..<50 { await Task { @MainActor in }.value }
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

    /// Enters control mode, drains the attach block, and lets the first reconcile finish.
    func connect() async {
        feed("\u{1b}P1000p%begin 1 1 0\n%end 1 1 0\n")
        await settle()
    }

    func feed(_ text: String) {
        connection.ingest(Data(text.utf8))
    }

    /// The network drops: commands still reach the transport, and nothing comes back.
    func goSilent() { silent = true }

    /// The network returns, and the transport delivers everything owed, in order.
    func resume() { silent = false }

    /// Lets the reconcile's first query time out after 15 seconds and its retry after 30.
    func runQueryTimeouts() async {
        await clock.waitForSleepers(1)
        await clock.advance(by: 15)
        await clock.waitForSleepers(1)
        await clock.advance(by: 30)
    }

    /// Answers queued commands until the view is quiet: no command waiting for a reply and no
    /// reconcile running or queued.
    func settle() async {
        for _ in 0..<2_000 {
            await Task { @MainActor in }.value
            answerPendingCommands()
            guard isQuiet else { continue }
            await Task { @MainActor in }.value
            if isQuiet { return }
        }
        let pending = connection.pendingCommandKindsForTesting
        Issue.record("the view never went quiet: pending=\(pending) reconciling=\(view.isReconciling)")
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
