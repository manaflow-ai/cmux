import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import Foundation
import Observation
import Testing
@testable import CmuxNextAgentPane
@testable import CmuxNextApp

/// The automatic Cloud machine update (``CloudMachineUpdates``): a ``CloudMachineUpdateTarget`` run
/// by a `DaemonUpdatePolicy` over that one machine (the app offers it to the shared one),
/// against a fake machine: its daemon's build and level and the answers of `cmux link machine
/// update`. The production policy updates it mid-turn from the first ask, with no wait for idle.
/// No VM and no daemon; the CLI itself is covered
/// by the Rust suites (`link/machine_update.rs`) and Update Machine by `CloudMoveTests`.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct CloudMachineUpdateTargetTests {
    nonisolated static let bundled = "abc123def456"
    nonisolated static let older = "a9b104f3cb7d"

    /// The production default (Leo: "OUR SHIT IS HARDLY EVER GOING TO GO IDLE"): a machine where an
    /// agent works is updated on the first ask, with no wait; the new daemon adopts the terminals
    /// and chats it interrupted.
    @Test func aBusyMachineIsUpdatedAtOnce() async throws {
        let machine = FakeCloudMachine(build: Self.older, level: .limited,
                                       answers: [CloudMoveCLI.Answer(ok: true, updated: true, build: Self.bundled)])
        let fixture = try CloudUpdateFixture()
        defer { fixture.remove() }
        await fixture.run(machine)

        #expect(machine.updates == 1)
        #expect(fixture.clock.sleeps.isEmpty)
        #expect(fixture.states == [.updating, .updated(build: Self.bundled)])
        #expect(machine.reconnects == 1, "the connection is pointed at the new daemon")
        #expect(fixture.ledger.targets == [CloudMachineUpdateTarget.id("vm-1"): "updated"])
    }

    /// The CLI cannot update now (another update of the machine runs): busy, asked again after
    /// the policy's backoff, then updated. An update ignores `whileBusy`: there is no idle check.
    @Test func aMachineTheCLICannotUpdateNowIsAskedAgain() async throws {
        let busyCLI = CloudMoveCLI.Answer(ok: false, errorCode: "machine_update_busy", error: "another update runs")
        let machine = FakeCloudMachine(build: Self.older, level: .limited,
                                       answers: [busyCLI, CloudMoveCLI.Answer(ok: true, updated: true, build: Self.bundled)])
        let fixture = try CloudUpdateFixture()
        defer { fixture.remove() }
        await fixture.run(machine)

        #expect(machine.updates == 2)
        #expect(fixture.clock.sleeps == [.seconds(120)])
        #expect(fixture.states == [.updating, .retrying, .updating, .updated(build: Self.bundled)])
        #expect(machine.reconnects == 2)
        #expect(fixture.ledger.targets == [CloudMachineUpdateTarget.id("vm-1"): "updated"])
    }

    /// A chat start brings the machine up (prod, 2026-11-05: the app's update of a just-resumed machine restarted
    /// its daemon mid-start, and the start failed "started but its agent didn't (cmux-tui connection closed:
    /// EOF)"): the update answers busy and runs after the policy's backoff, once the start is done. Before, it ran
    /// at once, under the start.
    @Test func aMachineAStartBringsUpIsUpdatedAfterTheStart() async throws {
        let machine = FakeCloudMachine(build: Self.older, level: .limited,
                                       answers: [CloudMoveCLI.Answer(ok: true, updated: true, build: Self.bundled)], starts: 1)
        let fixture = try CloudUpdateFixture()
        defer { fixture.remove() }
        await fixture.run(machine)

        #expect(machine.updates == 1, "the update runs once, after the start")
        #expect(fixture.clock.sleeps == [.seconds(120)], "the start held the update for one backoff")
        #expect(fixture.states == [.updating, .retrying, .updating, .updated(build: Self.bundled)])
        #expect(fixture.ledger.targets == [CloudMachineUpdateTarget.id("vm-1"): "updated"])
    }

    /// A machine whose daemon the app refused cannot take a start until it is updated: a start waits for that
    /// update, so it is never held (review of #36555).
    @Test func aRefusedMachineAStartWaitsOnIsUpdatedAtOnce() async throws {
        let machine = FakeCloudMachine(build: nil, level: .incompatible,
                                       answers: [CloudMoveCLI.Answer(ok: true, updated: true, build: Self.bundled)], starts: 1)
        let fixture = try CloudUpdateFixture()
        defer { fixture.remove() }
        await fixture.run(machine)

        #expect(machine.updates == 1)
        #expect(fixture.clock.sleeps.isEmpty, "the start did not hold the update it waits for")
        #expect(fixture.states == [.updating, .updated(build: Self.bundled)])
    }

    /// An update already running when a start comes: the start waits until that turn ended
    /// (``DaemonUpdatePolicy/turnRunning(_:)``), so its agent starts on the new daemon, not the one being replaced.
    @Test func aStartWaitsOutAnUpdateThatRunsNow() async throws {
        let fixture = try CloudUpdateFixture()
        defer { fixture.remove() }
        let (began, beganNow) = AsyncStream<Void>.makeStream()
        let (release, releaseNow) = AsyncStream<Void>.makeStream()
        let source = CloudMachineUpdateTarget.Source(
            daemon: { CloudMachineUpdateTarget.Daemon(build: Self.older, level: .limited) },
            update: {
                beganNow.yield()
                for await _ in release { break }
                return CloudMoveCLI.Answer(ok: true, updated: true, build: Self.bundled)
            },
            reconnect: { _ in })
        let target = CloudMachineUpdateTarget(machineID: "vm-1", displayName: "Leo VM", source: source, enabled: { true })
        let policy = DaemonUpdatePolicy(DaemonUpdatePolicy.Dependencies(
            bundledBuild: { Self.bundled }, targets: { [target] }, enabled: { true }, report: { _ in },
            directory: fixture.directory, clock: fixture.clock))
        #expect(await policy.turnRunning(target.id) == false, "no update runs: a start does not wait")
        await policy.offer(target)
        for await _ in began { break }
        let waiter = Task { await policy.turnRunning(target.id) }
        while !(await policy.awaitsTurn(target.id)) { await Task.yield() }
        releaseNow.yield()
        #expect(await waiter.value, "the start waited for the running update")
        await policy.drained()
        #expect(await policy.turnRunning(target.id) == false)
    }

    /// The start's own wait (``CloudWait/linked(within:_:updating:)`` over ``DaemonUpdatePolicy/turnRunning(_:)``): its
    /// link came up on the daemon an update is replacing, so it links again once that update ended, and only then.
    @Test func aStartLinksAgainOnceTheUpdateRunningUnderItEnds() async throws {
        let fixture = try CloudUpdateFixture()
        defer { fixture.remove() }
        let (began, beganNow) = AsyncStream<Void>.makeStream()
        let (release, releaseNow) = AsyncStream<Void>.makeStream()
        let source = CloudMachineUpdateTarget.Source(
            daemon: { CloudMachineUpdateTarget.Daemon(build: Self.older, level: .limited) },
            update: {
                beganNow.yield()
                for await _ in release { break }
                return CloudMoveCLI.Answer(ok: true, updated: true, build: Self.bundled)
            },
            reconnect: { _ in })
        let target = CloudMachineUpdateTarget(machineID: "vm-1", displayName: "Leo VM", source: source, enabled: { true })
        let policy = DaemonUpdatePolicy(DaemonUpdatePolicy.Dependencies(
            bundledBuild: { Self.bundled }, targets: { [target] }, enabled: { true }, report: { _ in },
            directory: fixture.directory, clock: fixture.clock))
        var links = 0
        #expect(await CloudWait.linked(within: .seconds(10), { links += 1; return true }) { await policy.turnRunning(target.id) })
        #expect(links == 1, "no update runs: the start links once")

        await policy.offer(target)
        for await _ in began { break }
        links = 0
        let start = Task { @MainActor in
            await CloudWait.linked(within: .seconds(10), { links += 1; return true }) { await policy.turnRunning(target.id) }
        }
        while !(await policy.awaitsTurn(target.id)) { await Task.yield() }
        #expect(links == 1, "the start linked again before the update ended")
        releaseNow.yield()
        #expect(await start.value)
        #expect(links == 2, "the start never linked again after the update restarted the daemon")
        await policy.drained()
    }

    /// A start whose link closed under it (EOF right after a resume) is tried once more once the link is back; any
    /// other failure, and a second EOF, throw as they are.
    @Test func aStartIsTriedOnceMoreOnlyAfterItsConnectionClosed() async throws {
        let closed = { (error: any Error) in if case DaemonError.connectionClosed = error { true } else { false } }
        var tries = 0, relinks = 0
        let started = try await CloudWait.retriedOnce({
            tries += 1
            if tries == 1 { throw DaemonError.connectionClosed(reason: "EOF") }
            return "session"
        }, closed: closed, relink: { relinks += 1; return true })
        #expect(started == "session")
        #expect((tries, relinks) == (2, 1))

        tries = 0; relinks = 0
        await #expect(throws: DaemonError.self) {
            try await CloudWait.retriedOnce({ () async throws -> String in tries += 1; throw DaemonError.connectionClosed(reason: "EOF") },
                                            closed: closed, relink: { relinks += 1; return true })
        }
        #expect((tries, relinks) == (2, 1), "a second EOF is the answer: no third try")

        tries = 0; relinks = 0
        await #expect(throws: DaemonError.self) {
            try await CloudWait.retriedOnce({ () async throws -> String in tries += 1; throw DaemonError.notConnected },
                                            closed: closed, relink: { relinks += 1; return true })
        }
        #expect((tries, relinks) == (1, 0), "only a closed connection is tried again")

        tries = 0
        await #expect(throws: DaemonError.self) {
            try await CloudWait.retriedOnce({ () async throws -> String in tries += 1; throw DaemonError.connectionClosed(reason: "EOF") },
                                            closed: closed, relink: { false })
        }
        #expect(tries == 1, "a link that never came back is not tried on")
    }

    /// Start matrix run 42125025387 (bcf992a1): a new machine's start failed "connect …/cmux-link-….sock failed: No such
    /// file or directory" while its carrier rebound the socket. That failure, and a refused one, are a dropped link,
    /// tried once more after a relink; another connect error (a socket this user may not open) is the answer.
    @Test func aMissingOrRefusedLinkSocketIsADroppedLink() async throws {
        let socket = "/tmp/cmux-apps/34fca0c266a4/cmux-link-15012149f41e.sock"
        #expect(CloudWait.linkDropped(DaemonError.connectFailed(path: socket, errno: ENOENT)))
        #expect(CloudWait.linkDropped(DaemonError.connectFailed(path: socket, errno: ECONNREFUSED)))
        #expect(CloudWait.linkDropped(DaemonError.connectionClosed(reason: "EOF")))
        #expect(!CloudWait.linkDropped(DaemonError.connectFailed(path: socket, errno: EACCES)))
        #expect(!CloudWait.linkDropped(DaemonError.notConnected))

        var tries = 0, relinks = 0
        let started = try await CloudWait.retriedOnce({
            tries += 1
            if tries == 1 { throw DaemonError.connectFailed(path: socket, errno: ENOENT) }
            return "session"
        }, closed: CloudWait.linkDropped, relink: { relinks += 1; return true })
        #expect(started == "session")
        #expect((tries, relinks) == (2, 1))
    }

    /// Cloud chat proof run 46167191461: a start failed "ccp-46167191461 refused to start the agent chat
    /// (agent_session.refused: daemon.restarting)": the machine's acpmux stopped under it. That refusal is a dropped link,
    /// tried once more; a refusal with another reason, or none, is the answer.
    @Test func aStartRefusedAsTheMachinesAcpmuxRestartsIsTriedAgain() async throws {
        let restarting = AgentRemoteStartRefusal(code: "agent_session.refused", machine: "ccp", reason: "daemon.restarting")
        #expect(CloudWait.linkDropped(restarting))
        #expect(!CloudWait.linkStale(restarting))
        #expect(!CloudWait.linkDropped(AgentRemoteStartRefusal(code: "agent_session.refused", machine: "ccp", reason: "permission.denied")))
        #expect(!CloudWait.linkDropped(AgentRemoteStartRefusal(code: "agent_session.refused", machine: "ccp")))

        var tries = 0
        let started = try await CloudWait.retriedOnce({
            tries += 1
            if tries == 1 { throw restarting }
            return "session"
        }, closed: CloudWait.linkDropped, relink: { true })
        #expect(started == "session")
        #expect(tries == 2)
    }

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

    /// cosmic-gray 2026-11-27: 2 AutoCloud starts failed "started but its agent didn't (timed out: identify (no progress
    /// for 10.0 s))": the retry's relink took the stale link the app still held. A first-request timeout is a stale link,
    /// and the relink sees that failure so it can make a new link; a closed or missing link is dropped, not stale.
    @Test func aFirstRequestTimeoutIsAStaleLinkTheRelinkSees() async throws {
        let identify = DaemonError.timedOut("identify (no progress for 10.0 s)")
        #expect(CloudWait.linkStale(identify))
        #expect(CloudWait.linkStale(DaemonError.timedOut("set-client-info (no progress for 10.0 s)")))
        #expect(CloudWait.linkDropped(identify))
        #expect(!CloudWait.linkStale(DaemonError.timedOut("agent-session-start (no progress for 10.0 s)")))
        #expect(!CloudWait.linkStale(DaemonError.connectionClosed(reason: "EOF")))
        #expect(!CloudWait.linkStale(DaemonError.connectFailed(path: "/tmp/x.sock", errno: ENOENT)))

        var tries = 0, staleRelinks = 0
        let started = try await CloudWait.retriedOnce({
            tries += 1
            if tries == 1 { throw identify }
            return "session"
        }, closed: CloudWait.linkDropped, relinkAfter: { if CloudWait.linkStale($0) { staleRelinks += 1 }; return true })
        #expect(started == "session")
        #expect((tries, staleRelinks) == (2, 1), "the relink never heard the link was stale")
    }

    /// The same run's root: a start an older daemon refused updates the machine and starts again, and the update
    /// restarts the daemon. The second start waits for the new handshake first; with no update turn it waits for nothing.
    @Test func aRefusedStartsUpdateWaitsForTheNewLinkBeforeStartingAgain() async {
        let link = HandshakeKey("conn-1:100:1"), clock = ContinuousClock()
        var updates = 0
        var began = clock.now
        let relinked = await CloudWait.updatedThenRelinked(handshake: { link.key }, relink: .seconds(30)) {
            updates += 1
            // The restart: the old link goes, and the new one comes back a moment after the update's turn ended.
            // task-owner: one test-scoped handshake change; the wait below observes it
            Task { @MainActor in
                link.key = nil
                try? await Task.sleep(for: .milliseconds(50))
                link.key = "conn-2:200:2"
            }
            return true
        }
        #expect(relinked)
        #expect(updates == 1)
        #expect(link.key == "conn-2:200:2", "the start tries again only once the new handshake is there")
        #expect(clock.now - began < .seconds(10), "the new handshake ends the wait, not its deadline")

        var asked = false
        #expect(await CloudWait.updatedThenRelinked(handshake: { asked = true; return "conn-1:100:1" }, relink: .seconds(5)) { false } == false)
        #expect(asked, "the handshake is read before the update")

        // A handshake that never changes (an update that did not restart the daemon) ends the wait at `relink`.
        began = clock.now
        #expect(await CloudWait.updatedThenRelinked(handshake: { "conn-1:100:1" }, relink: .milliseconds(200)) { true })
        #expect(clock.now - began < .seconds(5))
    }

    @Test func theStartGateCountsEachStartOfAMachine() {
        let gate = CloudStartGate()
        gate.enter("vm-1")
        gate.enter("vm-1")
        gate.leave("vm-1")
        #expect(gate.contains("vm-1"), "one start of two still brings it up")
        #expect(!gate.contains("vm-2"))
        gate.leave("vm-1")
        #expect(!gate.contains("vm-1"))
    }

    /// A start whose agent runs holds the machine through its first turn, so the update turned away during the
    /// start does not restart the daemon under the first reply (prod probe 2026-11-23T19:54Z: 146.8 s after the start).
    @Test func theStartGateHoldsTheMachineThroughTheFirstTurn() {
        var clock = ContinuousClock.now
        let gate = CloudStartGate(now: { clock })
        gate.enter("vm-1")
        gate.started("vm-1")
        gate.leave("vm-1")
        #expect(gate.contains("vm-1"), "the first turn runs")
        clock += .seconds(120)
        #expect(gate.contains("vm-1"), "the update's first busy retry still finds it held")
        clock += .seconds(61)
        #expect(!gate.contains("vm-1"), "after the hold the update runs")
        gate.enter("vm-2")
        gate.leave("vm-2")
        #expect(!gate.contains("vm-2"), "a start that failed holds nothing")
    }

    /// The composer's start (`cloud start-chat`) runs inside the gate and holds the machine after it only when it succeeded.
    @Test func theComposersStartIsHeldAndHoldsOnlyWhenItSucceeded() async {
        var clock = ContinuousClock.now
        let gate = CloudStartGate(now: { clock })
        let inside = try? await gate.holding("vm-1") { gate.contains("vm-1") }
        #expect(inside == true, "held while the start runs")
        #expect(gate.contains("vm-1"), "and through the first turn")
        clock += CloudStartGate.firstTurnHold
        #expect(!gate.contains("vm-1"))
        struct Refused: Error {}
        _ = try? await gate.holding("vm-2") { throw Refused() }
        #expect(!gate.contains("vm-2"), "a failed start holds nothing")
    }

    /// cmux#55519: the composer's start holds its machine from before the link connects, through the hand-over to the start's
    /// steps, so the automatic update its handshake offers answers busy. RED before: the gate was entered only after the
    /// connect and the route check, and the update restarted the daemon under the start (a warm spare, about 21 s).
    @Test func theComposersStartHoldsItsMachineFromBeforeTheConnectWithNoGap() async throws {
        var clock = ContinuousClock.now
        let gate = CloudStartGate(now: { clock }) // the update's `starting` is `gate.contains` (CloudMachineUpdates.target)
        let heldDuringConnect = try await gate.entering("vm-1") { gate.contains("vm-1") } // the handshake's offer, mid-connect
        #expect(heldDuringConnect, "no restart while the link comes up")
        #expect(gate.contains("vm-1"), "still held between the connect and the start's steps")
        let inside = try await gate.holding("vm-1", entered: true) { gate.contains("vm-1") }
        #expect(inside, "the steps take the same hold over")
        #expect(gate.contains("vm-1"), "and through the first turn")
        clock += CloudStartGate.firstTurnHold
        #expect(!gate.contains("vm-1"), "one hold, not two: it ends after the first turn")
        struct Refused: Error {}
        _ = try? await gate.entering("vm-2") { throw Refused() }
        #expect(!gate.contains("vm-2"), "a connect that failed holds nothing")
        gate.enter("vm-3")
        _ = try? await gate.holding("vm-3", entered: true) { throw Refused() }
        #expect(!gate.contains("vm-3"), "a start that failed after its connect lets go of the hold it took over")
    }

    /// A refused daemon can't connect, so nothing on it is in use through the app: it goes first,
    /// though its build is unknown.
    @Test func anIncompatibleMachineUpdatesRightAway() async throws {
        let machine = FakeCloudMachine(build: nil, level: .incompatible,
                                       answers: [CloudMoveCLI.Answer(ok: true, updated: true, build: Self.bundled)])
        let fixture = try CloudUpdateFixture()
        defer { fixture.remove() }
        #expect(await fixture.target(machine).currentBuild() == nil)
        #expect(await fixture.target(machine).urgent)
        await fixture.run(machine)

        #expect(machine.updates == 1)
        #expect(fixture.clock.sleeps.isEmpty)
        #expect(fixture.states == [.updating, .updated(build: Self.bundled)])
        #expect(machine.reconnects == 1, "the waiting connect is woken")
    }

    /// A daemon the app reads as refused that names the app's own build (a Cloud capture, 2026-11-07: a link
    /// whose identify left out capabilities the app requires) is left alone: an update cannot change what it
    /// runs, and each one dropped the link under a chat start ("started but its agent didn't (cmux-tui
    /// connection closed: EOF)") on every reconnect.
    @Test func anIncompatibleMachineOnTheAppsBuildIsLeftAlone() async throws {
        let machine = FakeCloudMachine(build: Self.bundled + "0123456789abcdef0123456789ab", level: .incompatible,
                                       answers: [CloudMoveCLI.Answer(ok: true, updated: true, build: Self.bundled)])
        let fixture = try CloudUpdateFixture()
        defer { fixture.remove() }
        await fixture.run(machine)

        #expect(machine.updates == 0)
        #expect(fixture.states.isEmpty)
    }

    /// A machine whose transport dropped and whose reconnect failed (review of #38130): the app still holds its
    /// last connection and the identity of its last handshake, which names the app's build, but no handshake is
    /// live. That old reading is not the machine's build now, so a daemon the app reads as refused still updates
    /// at once instead of being left alone as "on the app's build".
    @Test func aDroppedMachineReportsNoBuildFromItsLastIdentity() async throws {
        let held = DaemonIdentity(buildCommit: Self.bundled + "0123456789abcdef0123456789ab",
                                  generation: DaemonGeneration(rawValue: "dropped"))
        for state in [DaemonConnectionState.disconnected("link down"), .connecting, .failed("no route to this host")] {
            #expect(DaemonService.liveIdentity(held, connected: true, state: state) == nil, "\(state)")
        }
        #expect(DaemonService.liveIdentity(held, connected: true, state: .connected(held)) == held, "a live handshake")
        #expect(DaemonService.liveIdentity(held, connected: false, state: .connected(held)) == nil, "no connection")

        let reading = DaemonService.liveIdentity(held, connected: true, state: .disconnected("link down"))
        let machine = FakeCloudMachine(build: reading?.buildCommit, level: .incompatible,
                                       answers: [CloudMoveCLI.Answer(ok: true, updated: true, build: Self.bundled)])
        let fixture = try CloudUpdateFixture()
        defer { fixture.remove() }
        #expect(await fixture.target(machine).currentBuild() == nil)
        await fixture.run(machine)

        #expect(machine.updates == 1)
        #expect(fixture.states == [.updating, .updated(build: Self.bundled)])
    }

    /// A machine with no daemon answer yet (neither connected nor refused) is left alone.
    @Test func aMachineThatHasNotAnsweredIsLeftAlone() async throws {
        let machine = FakeCloudMachine(build: nil, level: .limited)
        machine.disconnect()
        let fixture = try CloudUpdateFixture()
        defer { fixture.remove() }
        await fixture.run(machine)
        #expect(machine.updates == 0)
        #expect(fixture.states.isEmpty)
    }

    /// A rollback is tried twice more in the background, then its state stays on the machine's row
    /// with no toast; the next connect's pass (the same build) does not run it again. A new app build does.
    @Test func aFailureIsRetriedQuietlyAndNotInALoop() async throws {
        let rolledBack = CloudMoveCLI.Answer(ok: false, errorCode: "machine_update_rolled_back",
                                             error: "the new daemon did not serve, so the machine runs its old build again")
        let machine = FakeCloudMachine(build: Self.older, level: .limited, answers: Array(repeating: rolledBack, count: 6))
        let fixture = try CloudUpdateFixture()
        defer { fixture.remove() }
        await fixture.run(machine)
        await fixture.run(machine)
        await fixture.run(machine)

        #expect(machine.updates == 3)
        #expect(fixture.board.targets[CloudMachineUpdateTarget.id("vm-1")]?.state == .failed(reason: rolledBack.error ?? "", rolledBack: true))
        #expect(fixture.board.otherMachines?.lines.first?.contains("Leo VM") == true)
        #expect(fixture.ledger.targets == [CloudMachineUpdateTarget.id("vm-1"): "rolledBack"])

        await fixture.run(machine, bundled: "fedcba987654")
        #expect(machine.updates == 6, "the app's next build tries again")
    }

    /// Leo's screen: "lofty-lemon-stoat runs a cmux too old to update in place. Use a new Cloud
    /// machine instead." as a toast on every nightly, for any machine that answers
    /// `machine_update_unsupported`. Now no toast and no failure: the machine's line says what
    /// still works, and it is not asked again on a later build while it runs the same build. Once
    /// it serves everything this app uses (repaired), its line goes, in the same run.
    @Test func aMachineTooOldToUpdateHasNoToastIsNotAskedEachBuildAndClearsOnceRepaired() async throws {
        let unsupported = CloudMoveCLI.Answer(ok: false, errorCode: "machine_update_unsupported", error: "too old to update in place")
        let machine = FakeCloudMachine(build: Self.older, level: .limited, answers: [unsupported])
        let fixture = try CloudUpdateFixture()
        defer { fixture.remove() }
        let id = CloudMachineUpdateTarget.id("vm-1")
        await fixture.run(machine)
        await fixture.run(machine, bundled: "fedcba987654")

        #expect(machine.updates == 1, "asked again on a later build")
        #expect(fixture.board.targets[id]?.state == .cannotUpdate(reason: CloudMachineUpdateStrings.unsupported("Leo VM")))
        #expect(fixture.board.otherMachines?.lines == [CloudMachineUpdateStrings.unsupported("Leo VM")])

        // Repaired: it serves everything this app uses, and its line goes at its next offer.
        let policy = fixture.policy(machine, bundled: "fedcba987654")
        machine.repair(build: "fedcba987654")
        await policy.offer(fixture.target(machine))
        await policy.drained()
        #expect(fixture.board.targets[id] == nil, "a repaired machine still says it cannot update")
        #expect(fixture.board.otherMachines == nil)
        #expect(machine.updates == 1)
    }

    /// `cloud.updateMachines` off: the machine reports no build and is not urgent, so the policy runs
    /// nothing, also for a machine it queued before. The shared store is set back before any await,
    /// so another suite's target never reads it off.
    @Test func theToggleOffMeansNoAutomaticUpdate() async throws {
        do {
            let store = TunableStore.shared
            store.activate(file: nil)
            store.register(CloudTunables.all)
            let key = CloudTunables.updateCloudMachinesAutomatically.key
            let previous = store.override(key)
            defer { store.set(key, previous) }
            store.set(key, nil)
            #expect(CloudTunables.updateCloudMachinesAutomatically.value, "on by default")
            store.set(key, .bool(false))
            #expect(!CloudTunables.updatesCloudMachines)
        }

        let machine = FakeCloudMachine(build: Self.older, level: .incompatible,
                                       answers: [CloudMoveCLI.Answer(ok: true, updated: true, build: Self.bundled)])
        let fixture = try CloudUpdateFixture()
        defer { fixture.remove() }
        await fixture.run(machine, enabled: { false })
        #expect(machine.updates == 0)
        #expect(fixture.states.isEmpty)
    }

    /// Each `link machine update` answer (cmux-tui `link/machine_update.rs`) as the policy's outcome.
    @Test func cliAnswersMapToOutcomes() {
        func outcome(_ code: String?, ok: Bool = false, updated: Bool = false, build: String? = nil, error: String? = "why") -> DaemonUpdateOutcome {
            CloudMachineUpdateTarget.outcome(CloudMoveCLI.Answer(ok: ok, errorCode: code, error: error, updated: updated, build: build), machine: "Leo VM")
        }
        #expect(outcome(nil, ok: true, updated: true, build: Self.bundled) == .updated(build: Self.bundled))
        #expect(outcome(nil, ok: true) == .current)
        // `--if-older`: the machine runs a newer build (or the same tree); left alone, not recorded.
        let notOlder = CloudMoveCLI.Answer(ok: true, updated: false, build: Self.older, notOlder: true)
        #expect(CloudMachineUpdateTarget.outcome(notOlder, machine: "Leo VM") == .handledElsewhere)
        #expect(DaemonUpdatePolicy.recorded(.handledElsewhere) == nil)
        #expect(!CloudMachineUpdateTarget.mayHaveRestarted(notOlder))
        #expect(outcome("machine_update_busy") == .busy)
        #expect(outcome("machine_unreachable") == .busy)
        #expect(outcome("machine_update_unavailable") == .needsBinary(target: CloudMachineUpdateTarget.cloudTarget))
        #expect(outcome("machine_update_download_failed") == .needsBinary(target: CloudMachineUpdateTarget.cloudTarget))
        // Too old to update in place: no failure (no toast), and its words say what still works,
        // never "use a new Cloud machine".
        #expect(outcome("machine_update_unsupported") == .unsupported(reason: CloudMachineUpdateStrings.unsupported("Leo VM")))
        #expect(CloudMachineUpdateStrings.unsupported("Leo VM").contains("keep working"))
        #expect(!CloudMachineUpdateStrings.unsupported("Leo VM").contains("new Cloud machine"))
        #expect(outcome("machine_update_rolled_back") == .rolledBack(reason: "why"))
        #expect(outcome("machine_update_pending") == .busy, "installed, the old daemon still runs: asked again, no toast")
        #expect(outcome("machine_update_unresolved") == .busy, "the CLI lost the machine before the outcome: asked again")
        // A daemon on someone's own build: left as it is, no toast, not recorded (Leo, 2026-11-02,
        // on "Couldn't update leo-cloud: the daemon does not run the installed binary").
        #expect(outcome("machine_update_foreign_daemon") == .held(reason: "why"))
        #expect(DaemonUpdatePolicy.recorded(outcome("machine_update_foreign_daemon")) == nil)
        #expect(!CloudMachineUpdateTarget.mayHaveRestarted(CloudMoveCLI.Answer(ok: false, errorCode: "machine_update_foreign_daemon", error: "why")))
        // A start's own run cut at its bound (a machine whose updater never takes an older build kept the CLI waiting
        // 25 minutes): held, so the queue moves on and no later start or update waits behind it; a start reads no change.
        #expect(outcome(CloudMoveCLI.machineUpdateAbandoned) == .held(reason: "why"))
        #expect(!outcome(CloudMoveCLI.machineUpdateAbandoned).mayHaveChangedTarget)
        #expect(DaemonUpdatePolicy.recorded(outcome(CloudMoveCLI.machineUpdateAbandoned)) == nil)
        #expect(outcome(CloudMoveCLI.badAnswer, error: nil) == .failed(reason: CloudMoveCLI.badAnswer))
        // Not final: nothing recorded, so a later connect or launch asks again.
        #expect(DaemonUpdatePolicy.recorded(outcome("machine_update_unavailable")) == nil)
        #expect(DaemonUpdatePolicy.recorded(outcome("machine_update_unsupported")) == "unsupported")
    }

    /// A machine that serves every capability this app uses but runs an older build is updated
    /// too (2026-10-27: a VM on 8b3b1891 served everything, so no app update ever reached it and
    /// the app's ledger had no `cloud:` entry). The CLI's `--if-older` decides older.
    @Test func aMachineThatServesEverythingOnAnOlderBuildIsUpdated() async throws {
        let machine = FakeCloudMachine(build: Self.older, level: .current,
                                       answers: [CloudMoveCLI.Answer(ok: true, updated: true, build: Self.bundled)])
        let fixture = try CloudUpdateFixture()
        defer { fixture.remove() }
        await fixture.run(machine)
        #expect(machine.updates == 1)
        #expect(fixture.states == [.updating, .updated(build: Self.bundled)])
        #expect(fixture.ledger.targets == [CloudMachineUpdateTarget.id("vm-1"): "updated"])
    }

    /// A machine on a newer build than this app's (`not_older` from `--if-older`) is never moved
    /// back: nothing changes, nothing is recorded, and its line goes.
    @Test func aMachineOnANewerBuildIsLeftAlone() async throws {
        let machine = FakeCloudMachine(build: Self.older, level: .current,
                                       answers: [CloudMoveCLI.Answer(ok: true, updated: false, build: Self.older, notOlder: true)])
        let fixture = try CloudUpdateFixture()
        defer { fixture.remove() }
        await fixture.run(machine)
        #expect(machine.updates == 1)
        #expect(machine.reconnectRestarts == [false], "the connection is left as it is")
        #expect(fixture.states == [.updating, .cleared])
        #expect(fixture.ledger.targets.isEmpty)
    }

    /// A toggle turned off after the policy read the machine: the CLI does not run.
    @Test func aToggleTurnedOffBeforeTheCLIRunsStopsTheUpdate() async throws {
        let machine = FakeCloudMachine(build: Self.older, level: .limited,
                                       answers: [CloudMoveCLI.Answer(ok: true, updated: true, build: Self.bundled)])
        let fixture = try CloudUpdateFixture()
        defer { fixture.remove() }
        let bundled = try #require(DaemonBuildCommit(Self.bundled))
        var target = fixture.target(machine)
        #expect(await target.currentBuild() == Self.older, "on when the policy reads the machine")
        target.enabled = { false }
        #expect(await target.update(to: bundled, whileBusy: false) == .busy)
        #expect(machine.updates == 0)
    }

    /// The CLI ran past its deadline: unknown, not a failure; asked again, then updated.
    @Test func aCLITimeoutIsAskedAgain() async throws {
        let machine = FakeCloudMachine(build: Self.older, level: .limited, timeouts: 1,
                                       answers: [CloudMoveCLI.Answer(ok: true, updated: true, build: Self.bundled)])
        let fixture = try CloudUpdateFixture()
        defer { fixture.remove() }
        await fixture.run(machine)
        #expect(machine.updates == 2)
        #expect(fixture.ledger.targets == [CloudMachineUpdateTarget.id("vm-1"): "updated"])
    }

    /// An update that reports another build than the one it was to: a failure, not an update.
    @Test func anUpdateToAnotherBuildIsAFailure() async throws {
        let machine = FakeCloudMachine(build: Self.older, level: .limited,
                                       answers: [CloudMoveCLI.Answer(ok: true, updated: true, build: "0123456789ab")])
        let fixture = try CloudUpdateFixture()
        defer { fixture.remove() }
        await fixture.run(machine)
        #expect(fixture.ledger.targets == [CloudMachineUpdateTarget.id("vm-1"): "failed"])
    }

    /// The CLI did not run to its answer (a kill, a crash): a failure, recorded once.
    @Test func aCLIErrorIsAFailure() async throws {
        let machine = FakeCloudMachine(build: Self.older, level: .limited, answers: [])
        let fixture = try CloudUpdateFixture()
        defer { fixture.remove() }
        await fixture.run(machine)
        #expect(machine.updates == 3, "tried twice more in the background")
        #expect(fixture.ledger.targets == [CloudMachineUpdateTarget.id("vm-1"): "failed"])
    }

    /// The header shows the update's line while it runs or retries; a failure stays until the machine is current.
    @Test func theHeaderShowsTheUpdateState() throws {
        let limited = "This machine runs cmux-tui 0.1.0 (a9b104f3cb7d). Update it to turn on every feature of this app."
        let event = { (state: DaemonUpdateEvent.State) in DaemonUpdateEvent(id: "cloud:vm-1", displayName: "Leo VM", state: state) }
        #expect(CloudCreationRows.withUpdate(limited, nil, compatibility: nil) == limited)
        #expect(CloudCreationRows.withUpdate(limited, event(.updating), compatibility: nil) == DaemonUpdateBoard.line(.updating))
        #expect(CloudCreationRows.withUpdate(limited, event(.retrying), compatibility: nil) == DaemonUpdateBoard.line(.retrying))
        let failed = DaemonUpdateEvent.State.failed(reason: "disk full", rolledBack: false)
        #expect(CloudCreationRows.withUpdate(limited, event(failed), compatibility: nil) == limited + "\n" + DaemonUpdateBoard.line(failed))
        #expect(CloudCreationRows.withUpdate(nil, event(.updated(build: Self.bundled)), compatibility: nil) == DaemonUpdateBoard.line(.updated(build: Self.bundled)))
        // One that cannot update in place: what still works, instead of "Update it".
        let cannot = DaemonUpdateEvent.State.cannotUpdate(reason: CloudMachineUpdateStrings.unsupported("Leo VM"))
        #expect(CloudCreationRows.withUpdate(limited, event(cannot), compatibility: nil) == CloudMachineUpdateStrings.unsupported("Leo VM"))

        // A failure stays while the machine runs another build than the update's, also one that
        // serves every capability; it goes once the machine runs that build.
        var running = try #require(DaemonCompatibility(refusal: .unsupportedProtocol(11)))
        running.level = .current
        running.buildCommit = Self.older
        var failure = event(failed)
        failure.build = try #require(DaemonBuildCommit(Self.bundled)).hash
        #expect(CloudCreationRows.withUpdate(nil, failure, compatibility: running) == DaemonUpdateBoard.line(failed),
                "an older build that serves every capability still shows the failure")
        running.buildCommit = Self.bundled + "0123456789abcdef0123456789"
        #expect(CloudCreationRows.withUpdate(nil, failure, compatibility: running) == nil, "the machine reached the build")
    }
}

/// A Cloud machine as the target sees it, shared with its closures.
nonisolated final class FakeCloudMachine: @unchecked Sendable {
    private let lock = NSLock()
    private var daemon: CloudMachineUpdateTarget.Daemon?
    /// Each update takes the next; none left throws, as a CLI that did not answer.
    private var answers: [CloudMoveCLI.Answer]
    /// The first this many updates run past the CLI's deadline.
    private var timeouts: Int
    /// What each update through the Cloud API's exec answers (``CloudLegacyMachineUpdate``); nil:
    /// the machine has no exec, so it has none.
    private var legacyAnswers: [CloudMoveCLI.Answer]?
    private var counts = (updates: 0, reconnects: 0, legacy: 0)
    private var judgedBuilds: [String] = []
    private var restarts: [Bool] = []
    /// The first this many updates find a chat start bringing the machine up (``CloudStartGate``).
    private var startsLeft: Int

    init(build: String?, level: DaemonCompatibility.Level, timeouts: Int = 0, answers: [CloudMoveCLI.Answer] = [],
         legacy: [CloudMoveCLI.Answer]? = nil, starts: Int = 0) {
        daemon = CloudMachineUpdateTarget.Daemon(build: build, level: level)
        startsLeft = starts
        self.timeouts = timeouts
        self.answers = answers
        legacyAnswers = legacy
    }

    var updates: Int { lock.withLock { counts.updates } }
    var reconnects: Int { lock.withLock { counts.reconnects } }
    var legacyUpdates: Int { lock.withLock { counts.legacy } }
    /// The build the CLI judged older, as each exec update got it.
    var legacyJudged: [String] { lock.withLock { judgedBuilds } }
    /// Each reconnect's `restarted`.
    var reconnectRestarts: [Bool] { lock.withLock { restarts } }

    func disconnect() { lock.withLock { daemon = nil } }

    /// The machine gets the Cloud API's exec (or this app a pinned build): updates through it answer `answers`.
    func allowLegacy(_ answers: [CloudMoveCLI.Answer]) { lock.withLock { legacyAnswers = answers } }

    /// The machine was reinstalled by hand: it now serves everything this app uses.
    func repair(build: String) { lock.withLock { daemon = CloudMachineUpdateTarget.Daemon(build: build, level: .current) } }

    struct NoAnswer: Error {}

    var source: CloudMachineUpdateTarget.Source {
        CloudMachineUpdateTarget.Source(
            daemon: { self.lock.withLock { self.daemon } },
            update: {
                try self.lock.withLock {
                    self.counts.updates += 1
                    if self.timeouts > 0 {
                        self.timeouts -= 1
                        throw DaemonError.timedOut("cmux link machine update")
                    }
                    guard !self.answers.isEmpty else { throw NoAnswer() }
                    let answer = self.answers.removeFirst()
                    if answer.ok, let build = answer.build { self.daemon = CloudMachineUpdateTarget.Daemon(build: build, level: .current) }
                    return answer
                }
            },
            reconnect: { restarted in
                self.lock.withLock {
                    self.counts.reconnects += 1
                    self.restarts.append(restarted)
                }
            },
            legacy: { _, judged in
                self.lock.withLock {
                    guard var answers = self.legacyAnswers else { return nil }
                    self.counts.legacy += 1
                    self.judgedBuilds.append(judged)
                    guard !answers.isEmpty else { return CloudMoveCLI.Answer(ok: false, errorCode: "machine_update_unresolved") }
                    let answer = answers.removeFirst()
                    self.legacyAnswers = answers
                    if answer.ok, let build = answer.build { self.daemon = CloudMachineUpdateTarget.Daemon(build: build, level: .current) }
                    return answer
                }
            },
            starting: {
                self.lock.withLock {
                    guard self.startsLeft > 0 else { return false }
                    self.startsLeft -= 1
                    return true
                }
            })
    }
}

/// A policy over one machine, as the shared one runs it, with a temporary ledger, a recording clock and its
/// own board.
@MainActor
final class CloudUpdateFixture {
    let root: URL
    let clock = CloudUpdateTestClock()
    let board = DaemonUpdateBoard()
    private(set) var events: [DaemonUpdateEvent] = []

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    var directory: URL { root }
    var states: [DaemonUpdateEvent.State] { events.map(\.state) }
    var ledger: DaemonUpdateLedger { DaemonUpdateLedger.read(directory, build: DaemonBuildCommit(CloudMachineUpdateTargetTests.bundled)?.hash ?? "") }

    /// The target of `machine`, its toggles on unless `enabled` says otherwise (never the shared store).
    func target(_ machine: FakeCloudMachine, enabled: @escaping @Sendable () -> Bool = { true }) -> CloudMachineUpdateTarget {
        CloudMachineUpdateTarget(machineID: "vm-1", displayName: "Leo VM", source: machine.source, enabled: enabled)
    }

    /// The production policy's defaults, over `machine` only.
    func run(_ machine: FakeCloudMachine, bundled: String = CloudMachineUpdateTargetTests.bundled,
             enabled: @escaping @Sendable () -> Bool = { true }) async {
        await policy(machine, bundled: bundled, enabled: enabled).run()
    }

    /// A policy over `machine` only, to run or to offer the machine to.
    func policy(_ machine: FakeCloudMachine, bundled: String = CloudMachineUpdateTargetTests.bundled,
                enabled: @escaping @Sendable () -> Bool = { true }) -> DaemonUpdatePolicy {
        let target = target(machine, enabled: enabled)
        let dependencies = DaemonUpdatePolicy.Dependencies(
            bundledBuild: { bundled }, targets: { [target] }, enabled: { true },
            report: { [weak self] event in await self?.record(event) }, directory: directory, clock: clock)
        return DaemonUpdatePolicy(dependencies)
    }

    private func record(_ event: DaemonUpdateEvent) {
        events.append(event)
        board.apply(event)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

/// A clock whose sleeps return at once and move its time, recording each one.
nonisolated final class CloudUpdateTestClock: Clock, @unchecked Sendable {
    nonisolated struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private let lock = NSLock()
    private var current = Instant(offset: .zero)
    private var slept: [Duration] = []

    var now: Instant { lock.withLock { current } }
    var minimumResolution: Duration { .zero }
    var sleeps: [Duration] { lock.withLock { slept } }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        lock.withLock {
            slept.append(current.duration(to: deadline))
            if current < deadline { current = deadline }
        }
    }
}

/// A machine's handshake key as the app observes it (``CloudMachineUpdates/handshake(_:machines:)``).
@MainActor @Observable private final class HandshakeKey {
    var key: String?
    init(_ key: String?) { self.key = key }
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
