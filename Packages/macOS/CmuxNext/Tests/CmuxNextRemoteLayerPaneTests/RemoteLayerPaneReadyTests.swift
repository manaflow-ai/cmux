import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxNextWakeupsTestSupport
import CmuxRemoteLayerWire
import Darwin
import Testing

/// A helper has ``RemoteLayerPaneSession/readyTimeout`` to say `ready`. An ordinary app opened as a helper (an app
/// added by its path that knows nothing of panes) never does, and its pane once spun in Starting for good: now cmux
/// ends it as Force Quit does and the pane says it never connected, with Reopen. Until then a helper that has not said
/// `ready` is starting, never not responding.
@MainActor @Suite(.serialized)
struct RemoteLayerPaneReadyTests {
    typealias Stand = RemoteLayerPaneSessionTests

    /// A program that never writes, reached by its socket: its socket is closed, and the pane shows why.
    @Test func aHelperThatNeverSaysReadyEndsAsOneThatNeverConnected() async throws {
        let clock = ManualClock()
        let launcher = Stand.StandInLauncher()
        let session = RemoteLayerPaneSession(source: .attach(socket: "/tmp/never-ready.sock"), launcher: launcher, clock: clock)
        let window = Stand.host(session)
        defer { window.close() }
        try await Stand.until { launcher.helpers.count == 1 }
        let helper = try #require(launcher.helpers.first)
        // cmux said hello and pinged; the program answers nothing. Both deadlines are set: the ping's and `ready`'s.
        try await Stand.until { helper.messages.contains { $0.type == "ping" } }
        try await Stand.until { Self.asleep(clock, until: RemoteLayerPaneSession.hangTimeout, RemoteLayerPaneSession.readyTimeout) }

        // The ping's deadline passes: a program that has not said `ready` is still starting, not hung.
        clock.advance(by: RemoteLayerPaneSession.hangTimeout)
        try await Stand.until { !Self.asleep(clock, until: RemoteLayerPaneSession.hangTimeout) }
        try await Task.sleep(for: .milliseconds(200)) // test: lets the passed hang check run on the main actor
        #expect(session.phase == .starting)
        #expect(session.view.statusState == "starting")

        clock.advance(by: RemoteLayerPaneSession.readyTimeout - RemoteLayerPaneSession.hangTimeout)
        try await Stand.until { if case .ended = session.phase { true } else { false } }
        #expect(session.phase == .ended(reason: RemoteLayerStrings.didNotConnect, crashed: true))
        #expect(session.view.statusState == "crashed")
        #expect(session.lastError == RemoteLayerStrings.didNotConnect)
        try await Stand.until { helper.closeReason == .endOfStream }

        // Reopen starts it again, with a new wait.
        session.start()
        #expect(session.starts == 2)
        try await Stand.until { launcher.helpers.count == 2 }
        #expect(session.phase == .starting)
    }

    /// A real program started as a helper that never writes (`sleep`, standing in for an app that knows nothing of
    /// panes): it is killed and reaped, as Force Quit does, and the pane says it never connected.
    @Test func aStartedProgramThatNeverConnectsIsEndedAsForceQuitDoes() async throws {
        let sleep = try RemoteLayerCode.file("/bin/sleep").get().signer
        let launcher = RemoteLayerHelperLauncher(running: RemoteLayerHelperPIDs(), approvals: RemoteLayerHelperApprovals(storage: .memory()),
                                                 ownCode: RemoteLayerOwnCode(helpers: [sleep]))
        let clock = ManualClock()
        let session = RemoteLayerPaneSession(source: .launch(path: "/bin/sleep", arguments: ["60"]), launcher: launcher, clock: clock)
        let window = Stand.host(session)
        defer { window.close() }
        try await Stand.until { session.pid > 0 }
        try await Stand.until { Self.asleep(clock, until: RemoteLayerPaneSession.hangTimeout, RemoteLayerPaneSession.readyTimeout) }

        clock.advance(by: RemoteLayerPaneSession.readyTimeout)
        try await Stand.until { if case .ended = session.phase { true } else { false } }
        #expect(session.phase == .ended(reason: RemoteLayerStrings.didNotConnect, crashed: true))
        #expect(session.exits == [RemoteLayerHelperExit.signaled(SIGKILL).description])
        #expect(session.pid == 0)
    }

    /// A helper slow to start says `ready` after the first ping's deadline: it was starting until then, never not
    /// responding, and runs; the wait for `ready` ends with it.
    @Test func aHelperReadyAfterThePingsDeadlineRuns() async throws {
        let clock = ManualClock()
        let launcher = Stand.StandInLauncher()
        let session = RemoteLayerPaneSession(source: Stand.source, launcher: launcher, clock: clock)
        let window = Stand.host(session)
        defer { window.close() }
        try await Stand.until { launcher.helpers.count == 1 }
        let helper = try #require(launcher.helpers.first)
        try await Stand.until { helper.messages.contains { $0.type == "ping" } }
        try await Stand.until { Self.asleep(clock, until: RemoteLayerPaneSession.hangTimeout, RemoteLayerPaneSession.readyTimeout) }
        clock.advance(by: RemoteLayerPaneSession.hangTimeout)
        try await Stand.until { !Self.asleep(clock, until: RemoteLayerPaneSession.hangTimeout) }
        try await Task.sleep(for: .milliseconds(200)) // test: lets the passed hang check run on the main actor
        #expect(session.phase == .starting)

        helper.send(.ready(.init(pid: 42, name: "Slow Starter")))
        helper.send(.resized(.init(width: 480, height: 320)))
        helper.send(.context(.init(id: 77)))
        try await Stand.until { session.phase == .running }
        let seq = try #require(helper.messages.compactMap(\.inputSequence).max())
        helper.send(.ack(.init(seq: seq)))
        try await Stand.until { session.ackedSeq == seq }
        clock.advance(by: RemoteLayerPaneSession.readyTimeout)
        try await Task.sleep(for: .milliseconds(200)) // test: a wait for `ready` still armed would end it here
        #expect(session.phase == .running)
    }

    /// Whether deadlines at each of `offsets` from the clock's start are asleep on `clock`.
    static func asleep(_ clock: ManualClock, until offsets: Duration...) -> Bool {
        let deadlines = Set(clock.sleeperDeadlines.map(\.offset))
        return offsets.allSatisfy(deadlines.contains)
    }
}
