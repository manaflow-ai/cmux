import Foundation
import Testing
@testable import CmuxMobileLive
import CmuxMobileTransport

/// The terminal's liveness check under a link that is silent or full (``TerminalLinkCheck``): an
/// unanswered ping on the attach channel reattaches only when the link itself round-trips while
/// the channel stays silent.
@MainActor @Suite struct TerminalLivenessLinkTests {
    /// A link whose own ping answers when the test lets it.
    final class Pongs: @unchecked Sendable {
        private let lock = NSLock()
        private var open = true
        private var waiting: [CheckedContinuation<Bool, Never>] = []
        private var asked = 0
        /// The link pings sent so far.
        var count: Int { lock.withLock { asked } }
        /// The link pings waiting for their pong.
        var held: Int { lock.withLock { waiting.count } }
        /// The link stops answering (an outage, or a pong behind an upload's bytes).
        func hold() { lock.withLock { open = false } }
        /// The link answers again, the held pings first.
        func release() {
            let held = lock.withLock { () -> [CheckedContinuation<Bool, Never>] in
                open = true
                defer { waiting = [] }
                return waiting
            }
            held.forEach { $0.resume(returning: true) }
        }
        func pong() async -> Bool {
            await withCheckedContinuation { continuation in
                let now = lock.withLock { () -> Bool in
                    asked += 1
                    if !open { waiting.append(continuation) }
                    return open
                }
                if now { continuation.resume(returning: true) }
            }
        }
    }

    private func session(_ daemon: FakeTerminalDaemon, _ channels: ChannelLog, _ pongs: Pongs,
                         clock: LinkTestClock) -> DaemonTerminalSession {
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let session = DaemonTerminalSession(surface: 7, clock: clock) {
            let channel = MutableChannel(try await link.openChannel(service: "daemon", args: [:]))
            channels.append(channel)
            return DaemonClient(channel: channel)
        }
        session.linkCheck = TerminalLinkCheck { await pongs.pong() }
        // A key's own request deadline runs on the wall clock; these tests watch the liveness check.
        session.inputRequestDeadline = .seconds(3600)
        return session
    }

    private func attaches(_ daemon: FakeTerminalDaemon) -> Int {
        daemon.recorded.filter { $0["cmd"] as? String == "attach-surface" }.count
    }

    private func pings(_ daemon: FakeTerminalDaemon) -> Int {
        daemon.recorded.filter { $0["cmd"] as? String == "ping" }.count
    }

    /// Attached, with one key typed and answered.
    private func attached(_ session: DaemonTerminalSession, _ daemon: FakeTerminalDaemon) async throws {
        session.start { _ in }
        try await waitUntil("the attach") { session.isAttached }
        session.send(Data("a".utf8))
        try await waitUntil("a typed") { daemon.recorded.contains { $0["cmd"] as? String == "send" } }
    }

    /// The whole link is silent for 3 s, from about 2 s before the check's ping: the ping's
    /// answer is late because the link was away, and nothing is wrong with the channel.
    @Test(.timeLimit(.minutes(3))) func aPingAcrossALinkOutageDoesNotReattach() async throws {
        let clock = LinkTestClock()
        defer { clock.stop() }
        let daemon = FakeTerminalDaemon()
        daemon.afterAttach = nil
        let channels = ChannelLog()
        let pongs = Pongs()
        let session = session(daemon, channels, pongs, clock: clock)
        defer { session.stop() }
        try await attached(session, daemon)

        // The outage: what the phone writes vanishes and the link's ping is not answered, for 3 s
        // of the session's clock.
        let channel = try #require(channels.last as? MutableChannel)
        let ends = clock.now.advanced(by: .seconds(3))
        channel.mute { clock.now < ends }
        pongs.hold()
        session.send(Data("x".utf8))
        try await waitUntil("x written into the outage") { channel.swallowed.count == 1 }

        var driver = SessionClockDriver(clock: clock, session: session, pingsAnswer: { clock.now >= ends })
        driver.linkAnswers = { clock.now >= ends }
        driver.beforeEachMove = { if clock.now >= ends { pongs.release() } }
        // The check pings 2 s into the outage and its timeout ends 1 s after the outage did.
        try await driver.run(for: .seconds(8))
        #expect(attaches(daemon) == 1, "the terminal reattached \(attaches(daemon) - 1) times over a 3 s link outage")
        #expect(session.isAttached)
        #expect(session.livenessArmed)
        #expect(pings(daemon) >= 1, "no ping reached the Mac after the outage")
    }

    /// An upload fills the link for 60 s: everything the terminal writes on its channel, and the
    /// link's own ping, waits behind the upload's bytes and arrives when it ends. Slow, not stuck.
    @Test(.timeLimit(.minutes(3))) func aLinkFullOfAnUploadForAMinuteNeverReattaches() async throws {
        let clock = LinkTestClock()
        defer { clock.stop() }
        let daemon = FakeTerminalDaemon()
        daemon.afterAttach = nil
        let channels = ChannelLog()
        let pongs = Pongs()
        let session = session(daemon, channels, pongs, clock: clock)
        defer { session.stop() }
        try await attached(session, daemon)

        let channel = try #require(channels.last as? MutableChannel)
        channel.hold()
        pongs.hold()
        // A key the upload holds back starts the check's clock, as an unanswered lease renewal does.
        session.send(Data("x".utf8))
        try await waitUntil("x written behind the upload") { channel.heldCount == 1 }

        var driver = SessionClockDriver(clock: clock, session: session, pingsAnswer: { false })
        driver.linkAnswers = { false }
        try await driver.run(for: .seconds(60))
        #expect(attaches(daemon) == 1, "the terminal reattached \(attaches(daemon) - 1) times under a 60 s upload")
        #expect(session.isAttached)

        // The upload ends: what waited arrives in the order it was written.
        try await channel.release()
        pongs.release()
        try await waitUntil("x typed once the upload ended") {
            daemon.recorded.contains { ($0["bytes"] as? String) == Data("x".utf8).base64EncodedString() }
        }
        try await SessionClockDriver(clock: clock, session: session).run(for: .seconds(6))
        #expect(attaches(daemon) == 1)
        #expect(session.isAttached)
        #expect(session.livenessArmed)
    }

    /// The attach channel is silent while the link round-trips: stuck, reattached as before, one
    /// link round trip and its grace later.
    @Test(.timeLimit(.minutes(3))) func aSilentChannelUnderALinkThatAnswersReattaches() async throws {
        let clock = LinkTestClock()
        defer { clock.stop() }
        let daemon = FakeTerminalDaemon()
        daemon.afterAttach = nil
        let channels = ChannelLog()
        let pongs = Pongs()
        let session = session(daemon, channels, pongs, clock: clock)
        defer { session.stop() }
        try await attached(session, daemon)

        let dead = try #require(channels.last as? MutableChannel)
        dead.mute()
        session.send(Data("x".utf8))
        try await waitUntil("x written into the silent channel") { dead.swallowed.count == 1 }
        var driver = SessionClockDriver(clock: clock, session: session, pingsAnswer: { false })
        driver.linkAnswers = { true }
        let took = try await driver.run("the reattach of a silent channel under a link that answers") {
            attaches(daemon) >= 2 && session.isAttached
        }
        let least = session.livenessSendWait + session.livenessPingTimeout + session.livenessLinkGrace
        let most = least + DaemonTerminalSession.livenessTick
        #expect(took >= least && took <= most, "reattach took \(took), not \(least) to \(most)")
        #expect(pongs.count == 1)
    }
}
