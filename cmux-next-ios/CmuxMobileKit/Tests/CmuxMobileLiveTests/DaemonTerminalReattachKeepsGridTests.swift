import CmuxMobileTerminal
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// T12 (Aziz, 2026-12-04, Antigravity in its inline mode on the phone): the Mac pane flipped
/// between its own grid and the phone's at random. Each flip is a SIGWINCH, and an inline agent
/// CLI answers one by clearing its scrollback and printing the whole conversation again, which
/// slowed the link further. A channel the phone gives up to attach again must not read as a
/// leave (hostd then releases the size and the Mac pane flips back to its own grid until the
/// next attach claims it again), and a stream the Mac stopped (`overflow`) or a lease refresh the
/// Mac no longer renews (`superseded`) must bring a reattach at once, before the lease ends.
@MainActor @Suite struct DaemonTerminalReattachKeepsGridTests {
    /// Every channel the session opened, with the code each was closed with.
    final class ClosingLog: @unchecked Sendable {
        private let lock = NSLock()
        private var codes: [String?] = []
        private var channels: [CodeChannel] = []
        func opened(_ channel: CodeChannel) {
            lock.withLock {
                channel.index = codes.count
                codes.append(nil)
                channels.append(channel)
            }
        }
        func closed(_ index: Int, code: String) { lock.withLock { if codes[index] == nil { codes[index] = code } } }
        var closeCodes: [String?] { lock.withLock { codes } }
        var count: Int { lock.withLock { codes.count } }
        var last: CodeChannel? { lock.withLock { channels.last } }
    }

    /// A daemon channel that records the code it was closed with and can push a daemon event.
    final class CodeChannel: LinkChannel, @unchecked Sendable {
        let id: UInt32
        var index = 0
        private let daemon: FakeTerminalDaemon
        private let log: ClosingLog
        private let stream: AsyncStream<Data>
        private let continuation: AsyncStream<Data>.Continuation
        private var iterator: AsyncStream<Data>.Iterator
        /// `resize-surface` answers `outcome: superseded` (the daemon retired this attach).
        var supersededResizes = false
        /// `ping` is never answered (its answer stuck behind the terminal's output).
        var silentPings = false
        /// `resize-surface` reaches the daemon but its answer never comes (stuck behind output).
        var unansweredResizes = false

        init(id: UInt32, daemon: FakeTerminalDaemon, log: ClosingLog) {
            self.id = id
            self.daemon = daemon
            self.log = log
            (stream, continuation) = AsyncStream.makeStream()
            iterator = stream.makeAsyncIterator()
        }

        func send(_ data: Data) async throws {
            for line in data.split(separator: 0x0A) {
                let lineData = Data(line)
                let object = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any]
                let cmd = object?["cmd"] as? String
                if cmd == "ping", silentPings { continue }
                if cmd == "resize-surface", unansweredResizes {
                    _ = daemon.respond("daemon", lineData)
                    continue
                }
                if cmd == "resize-surface", supersededResizes, let id = object?["id"] as? String {
                    _ = daemon.respond("daemon", lineData)
                    continuation.yield(FakeTerminalDaemon.line(["id": id, "ok": true, "data": ["accepted": false, "reservation_id": NSNull(), "outcome": "superseded"]]))
                    continue
                }
                for reply in daemon.respond("daemon", lineData) { continuation.yield(reply) }
            }
        }

        func receive() async throws -> Data? { await iterator.next() }

        func push(_ event: [String: Any]) { continuation.yield(FakeTerminalDaemon.line(event)) }

        func close(code: String, reason: String) async {
            log.closed(index, code: code)
            continuation.finish()
        }
    }

    /// A session whose liveness waits are an hour unless the test sets them; a test of the
    /// liveness check gives it a ``LinkTestClock`` and moves it (``SessionClockDriver``).
    private func session(_ daemon: FakeTerminalDaemon, _ log: ClosingLog, clock: any Clock<Duration> = ContinuousClock(),
                         configure: @escaping @Sendable (CodeChannel) -> Void = { _ in }) -> DaemonTerminalSession {
        let ids = ChannelIDs()
        return DaemonTerminalSession.patient(surface: 7, clientInfo: ["device_kind": "iphone"], clock: clock) {
            let channel = CodeChannel(id: ids.next(), daemon: daemon, log: log)
            configure(channel)
            log.opened(channel)
            return DaemonClient(channel: channel)
        }
    }

    final class ChannelIDs: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt32 = 1
        func next() -> UInt32 { lock.withLock { defer { value += 2 }; return value } }
    }

    private func commands(_ daemon: FakeTerminalDaemon, _ cmd: String) -> [[String: Any]] {
        daemon.recorded.filter { $0["cmd"] as? String == cmd }
    }

    private func leasedDaemon() -> FakeTerminalDaemon {
        let daemon = FakeTerminalDaemon()
        daemon.initialSize = true
        daemon.shortSizeLease = true
        daemon.afterAttach = nil
        return daemon
    }

    /// The liveness check gives up on a silent channel: it closes it as a reattach (hostd keeps
    /// the Mac's hold on the grid), not as a leave, and sends no release; the next attach
    /// carries the same size.
    @Test func aChannelGivenUpByTheLivenessCheckClosesAsAReattachAndKeepsTheSize() async throws {
        let daemon = leasedDaemon()
        let log = ClosingLog()
        let clock = LinkTestClock()
        defer { clock.stop() }
        let session = session(daemon, log, clock: clock) { $0.silentPings = true }
        session.livenessQuietWait = .milliseconds(300)
        session.livenessPingTimeout = .milliseconds(200)
        session.resize(columns: 54, rows: 42)
        session.start { _ in }
        try await waitUntil("the attach") { session.isAttached }
        try await SessionClockDriver(clock: clock, session: session, pingsAnswer: { false })
            .run("the channel given up and attached again") { log.count >= 2 && commands(daemon, "attach-surface").count >= 2 }
        let first = try #require(log.closeCodes.first ?? nil)
        #expect(first == DaemonClient.reattachCloseCode, "the given-up channel closed as \(first), which hostd reads as a leave")
        #expect(commands(daemon, "release-surface-size").isEmpty, "a reattach released the size")
        let attaches = commands(daemon, "attach-surface")
        #expect(attaches.allSatisfy { $0["cols"] as? Int == 54 && $0["rows"] as? Int == 42 })
        session.stop()
    }

    /// The Mac stopped this attach's stream (`overflow`, the phone fell behind): the session
    /// attaches again at once, with its size and without releasing it.
    @Test func aStreamTheMacStoppedAttachesAgainAtOnceWithTheSameSize() async throws {
        let daemon = leasedDaemon()
        let log = ClosingLog()
        let session = session(daemon, log)
        session.livenessQuietWait = .seconds(3600)
        session.resize(columns: 54, rows: 42)
        session.start { _ in }
        try await waitUntil { session.isAttached }
        let attached = commands(daemon, "attach-surface").count
        log.last?.push(["event": "overflow", "scope": "surface", "surface": 7, "error": "surface stream fell behind; reattach the surface"])
        try await waitUntil { commands(daemon, "attach-surface").count > attached && session.isAttached }
        #expect(log.closeCodes.first ?? nil == DaemonClient.reattachCloseCode)
        #expect(commands(daemon, "release-surface-size").isEmpty, "the reattach released the size")
        let reattach = try #require(commands(daemon, "attach-surface").last)
        #expect(reattach["cols"] as? Int == 54)
        #expect(reattach["rows"] as? Int == 42)
        session.stop()
    }

    /// A lease refresh answered `superseded` renews nothing: the session attaches again before
    /// the lease runs out instead of refreshing a retired attach until the Mac pane flips.
    @Test func aSupersededLeaseRefreshAttachesAgain() async throws {
        let daemon = leasedDaemon()
        let log = ClosingLog()
        let session = session(daemon, log) { channel in
            // Only the first attach is retired.
            if channel.id == 1 { channel.supersededResizes = true }
        }
        session.livenessQuietWait = .seconds(3600)
        session.shortLeaseRefresh = .milliseconds(50)
        session.resize(columns: 54, rows: 42)
        session.start { _ in }
        try await waitUntil { commands(daemon, "attach-surface").count >= 2 && session.isAttached }
        #expect(log.closeCodes.first ?? nil == DaemonClient.reattachCloseCode)
        #expect(commands(daemon, "release-surface-size").isEmpty)
        session.stop()
    }

    /// A lease renewal left unanswered while output keeps coming: its answer waits behind that
    /// output, so the screen is at least that far behind the Mac. The liveness check pings, and
    /// when the ping is not answered either, the session attaches again with the same size,
    /// closing as a reattach. Before, any output counted as proof of life: on a link slower than
    /// the agent's output the phone drew a backlog tens of seconds old, the Mac dropped the
    /// stalled connection, and its pane went back to its own grid (T12, real-daemon run).
    @Test func aRenewalLeftUnansweredUnderOutputAttachesAgain() async throws {
        let daemon = leasedDaemon()
        let log = ClosingLog()
        let clock = LinkTestClock()
        defer { clock.stop() }
        let session = session(daemon, log, clock: clock) { channel in
            if channel.id == 1 {
                channel.unansweredResizes = true
                channel.silentPings = true
            }
        }
        session.livenessSendWait = .milliseconds(300)
        session.livenessPingTimeout = .milliseconds(200)
        session.shortLeaseRefresh = .milliseconds(100)
        session.resize(columns: 54, rows: 42)
        var shown = 0
        session.start { event in if case .output = event { shown += 1 } }
        try await waitUntil("the attach") { session.isAttached }
        let first = try #require(log.last)
        // Output keeps coming: a frame between every two of the check's looks, shown before
        // the clock moves, until the first channel is given up.
        var pushed = shown
        let driver = SessionClockDriver(clock: clock, session: session, pingsAnswer: { log.count >= 2 }, beforeEachMove: {
            guard log.count == 1 else { return }
            first.push(["event": "output", "surface": 7, "data": Data("x".utf8).base64EncodedString()])
            pushed += 1
            try await waitUntil("the frame shown") { shown >= pushed }
        })
        try await driver.run("the reattach") { commands(daemon, "attach-surface").count >= 2 && session.isAttached }
        #expect(pushed > 1, "no output came while the renewal went unanswered")
        #expect(log.closeCodes.first ?? nil == DaemonClient.reattachCloseCode)
        #expect(commands(daemon, "release-surface-size").isEmpty, "the reattach released the size")
        let reattach = try #require(commands(daemon, "attach-surface").last)
        #expect(reattach["cols"] as? Int == 54)
        #expect(reattach["rows"] as? Int == 42)
        session.stop()
    }

    /// The person leaving still releases: `stop` closes as a leave after its release.
    @Test func stoppingStillReleasesAndClosesAsALeave() async throws {
        let daemon = leasedDaemon()
        let log = ClosingLog()
        let session = session(daemon, log)
        session.livenessQuietWait = .seconds(3600)
        session.resize(columns: 54, rows: 42)
        session.start { _ in }
        try await waitUntil { session.isAttached }
        session.stop()
        try await waitUntil { commands(daemon, "release-surface-size").count == 1 && log.closeCodes.first ?? nil != nil }
        #expect(log.closeCodes.first ?? nil == "eof")
    }
}
