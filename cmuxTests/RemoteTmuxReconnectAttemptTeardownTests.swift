import CmuxFoundation
import Darwin
import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// Waits, boundedly, until `clock` has `count` sleeps registered. A bare `waitUntilSleeping` never
/// returns when the code under test does not sleep at all, and that hangs the whole test host
/// instead of failing the test.
@MainActor
private func waitForSleepers(_ clock: SidebarTestManualClock, count: Int) async -> Bool {
    await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) { clock.sleeperCount == count }
}

/// A reconnect attempt that stops at a credential prompt has to be ended before the next one starts.
///
/// A transport that authenticates itself prints its prompt and waits, so the attempt's process is
/// still running when the retry is scheduled. Spawning over it leaves that client alive with
/// nothing holding it, and one more is left behind on every retry.
@MainActor
@Suite(.serialized) struct RemoteTmuxReconnectAttemptTeardownTests {
    /// Stands in for a transport that signs in by itself: no ssh master, so no login to park behind.
    struct SelfAuthenticatingProfile: RemoteTmuxTransportProfile {
        let executable: String
        func executablePath() -> String { executable }
        func controlStreamArgv(host: RemoteTmuxHost, sessionName: String, mode: RemoteTmuxControlAttachMode) -> [String] { [] }
        func oneShotArgv(host: RemoteTmuxHost, remoteCommand: String) -> [String] { [] }
        var requiresPseudoTerminal: Bool { false }
        var remoteHalfSurvivesLocalExit: Bool { false }
        var authenticationIsSSHShaped: Bool { false }
    }

    @Test(.timeLimit(.minutes(1)))
    func stoppingAReleasedConnectionStillReapsATransportThatIgnoresTermination() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-tmux-termination-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pidFile = root.appendingPathComponent("pid")
        let client = root.appendingPathComponent("client")
        try """
        #!/bin/sh
        trap '' TERM
        echo "$$" > '\(pidFile.path)'
        printf '\\033P1000p%%begin 1 1 0\\n%%end 1 1 0\\n'
        sleep 60 &
        wait $!
        """.write(to: client, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: client.path)

        var connection: RemoteTmuxControlConnection? = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "termination@example.test"), sessionName: "dev",
            transportProfile: SelfAuthenticatingProfile(executable: client.path))
        defer { connection?.stop() }
        try connection?.start()
        try #require(await connection?.waitUntilConnected() == true)
        let pidText = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try #require(pid_t(pidText))
        let identities = RemoteTmuxControlConnection.processTree(root: pid)
            .compactMap { AgentPIDProcessIdentity(pid: $0) }
        try #require(!identities.isEmpty)
        defer {
            for identity in identities where AgentPIDProcessIdentity(pid: identity.pid) == identity {
                _ = Darwin.kill(identity.pid, SIGKILL)
            }
        }

        connection?.stop()
        connection = nil
        let reaped = await AppKitTestEventPump().waitUntil(timeout: .seconds(10)) {
            identities.allSatisfy { AgentPIDProcessIdentity(pid: $0.pid) != $0 }
        }
        #expect(reaped, "the stopped stream's process tree must be reaped after its consumer releases it")
    }

    /// Writes a client that reaches control mode on the launches in `connectingLaunches` and, on
    /// every other launch, prints a security-key prompt and waits for the test to tap. Each launch
    /// appends a line to `launches`, and its tap is the fifo `tap-<launch>`. The client holds the
    /// fifo open from before the prompt, so a tap written as soon as the connection sees the prompt
    /// is kept even if the reader has not started yet. A fifo drops what was written once nobody
    /// has it open.
    static func securityKeyClient(in root: URL, connectingLaunches: Set<Int>) throws -> URL {
        let countURL = root.appendingPathComponent("launches")
        let clientURL = root.appendingPathComponent("client")
        let connecting = connectingLaunches.sorted().map(String.init).joined(separator: " ")
        try """
        #!/bin/sh
        echo launch >> '\(countURL.path)'
        launches=$(wc -l < '\(countURL.path)' | tr -d ' ')
        case " \(connecting) " in
          *" $launches "*) ;;
          *)
            mkfifo '\(root.path)/tap-'"$launches"
            exec 3<> '\(root.path)/tap-'"$launches"
            printf 'Confirm user presence for key ECDSA-SK SHA256:test'
            head -n 1 <&3 > /dev/null &
            wait $!
            printf '\\n'
            ;;
        esac
        printf '\\033P1000p%%begin 1 1 0\\n%%end 1 1 0\\n'
        sleep 60 &
        wait $!
        """.write(to: clientURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: clientURL.path)
        return clientURL
    }

    static func launchCount(in root: URL) -> Int {
        let text = (try? String(contentsOf: root.appendingPathComponent("launches"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").count
    }

    static func tap(_ launch: Int, in root: URL) throws {
        let fifo = try FileHandle(forUpdating: root.appendingPathComponent("tap-\(launch)"))
        defer { try? fifo.close() }
        fifo.write(Data("tap\n".utf8))
    }

    /// The loop from the field: a host comes back, the reconnect attempt's login asks for a
    /// security-key tap, and the attempt was torn down the moment its prompt appeared. Each retry
    /// was a new connection asking for a new tap, so a tap could only ever answer an attempt that
    /// was already dead. The attempt that asked has to still be there when the tap comes.
    @Test(.timeLimit(.minutes(1)))
    func aReconnectAttemptAtAPromptIsKeptUntilItsLoginFinishes() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-login-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = try Self.securityKeyClient(in: root, connectingLaunches: [1])

        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "login-\(UUID().uuidString)@example.test"),
            sessionName: "dev",
            transportProfile: SelfAuthenticatingProfile(executable: client.path),
            // A clock nobody advances, so the login window cannot close however slow the host is.
            transportLoginClock: SidebarTestManualClock()
        )
        try connection.start()
        defer { connection.stop() }
        try #require(await connection.waitUntilConnected())

        connection.beginReconnecting()
        let prompted = await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            connection.connectionState == .reconnecting && connection.isAwaitingCredentials
        }
        try #require(prompted, "the second client's prompt never reached the connection")

        try Self.tap(2, in: root)
        let settled = await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            connection.connectionState == .connected || Self.launchCount(in: root) > 2
        }
        #expect(settled, "neither the tapped attempt nor a retry happened")
        #expect(
            connection.connectionState == .connected,
            "the attempt whose login was tapped must be the one that connects"
        )
        #expect(Self.launchCount(in: root) == 2, "a retry was started while the login could still finish")
    }

    /// The same defect on a first attach: the attach ended at the prompt, so the tap it was asking
    /// for answered a process that was already gone.
    @Test(.timeLimit(.minutes(1)))
    func aFirstAttachAtAPromptIsKeptUntilItsLoginFinishes() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-first-login-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = try Self.securityKeyClient(in: root, connectingLaunches: [])

        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "first-login-\(UUID().uuidString)@example.test"),
            sessionName: "dev",
            transportProfile: SelfAuthenticatingProfile(executable: client.path),
            // A clock nobody advances, so the login window cannot close however slow the host is.
            transportLoginClock: SidebarTestManualClock()
        )
        try connection.start()
        defer { connection.stop() }
        let prompted = await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            connection.isAwaitingCredentials
        }
        try #require(prompted, "the client's prompt never reached the connection")

        try Self.tap(1, in: root)
        let settled = await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            connection.connectionState == .connected || connection.connectionState == .ended
        }
        #expect(settled)
        #expect(
            connection.connectionState == .connected,
            "the attach whose login was tapped must connect instead of ending at the prompt"
        )
        #expect(Self.launchCount(in: root) == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func anAttemptStoppedAtAPromptIsEndedBeforeTheNextOneStarts() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-attempt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let countURL = root.appendingPathComponent("launches")
        let eventsURL = root.appendingPathComponent("events")

        // The first client reaches control mode. The second prints a prompt and waits, the way a
        // client does when its sign-in has lapsed, and nobody answers it. The third gets straight
        // in, as a new connection does once something else has signed in to the host. Each appends
        // a line when it starts and when it is signalled to stop. Closing its stdin does not end it,
        // as it does not end a real one.
        let clientURL = root.appendingPathComponent("client")
        try """
        #!/bin/sh
        echo launch >> '\(countURL.path)'
        launches=$(wc -l < '\(countURL.path)' | tr -d ' ')
        trap 'echo "ended $launches" >> '\\''\(eventsURL.path)'\\''; exit 0' TERM
        echo "started $launches" >> '\(eventsURL.path)'
        if [ "$launches" -eq 2 ]; then
          printf 'Passcode: '
        else
          printf '\\033P1000p%%begin 1 1 0\\n%%end 1 1 0\\n'
        fi
        sleep 60 &
        wait $!
        echo "ended $launches" >> '\(eventsURL.path)'
        """.write(to: clientURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: clientURL.path)
        func events() -> [String] {
            ((try? String(contentsOf: eventsURL, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }

        let clock = SidebarTestManualClock()
        let window = RemoteTmuxControlConnection.defaultTransportLoginWindow
        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "attempt-\(UUID().uuidString)@example.test"),
            sessionName: "dev",
            transportProfile: SelfAuthenticatingProfile(executable: clientURL.path),
            transportLoginClock: clock
        )
        try connection.start()
        defer { connection.stop() }
        try #require(await connection.waitUntilConnected())

        connection.beginReconnecting()
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            connection.connectionState == .reconnecting && connection.isHoldingForTransportLogin
        }, "the second client's prompt never reached the connection")
        #expect(Self.launchCount(in: root) == 2, "nothing may retry while the login window is open")

        // Nobody answers, and the window closes.
        try #require(await waitForSleepers(clock, count: 1), "the login window was never armed")
        clock.advance(by: window)

        let retried = await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            events().contains("started 3")
        }
        let seen = events()
        try #require(retried, "no retry was started after the login window closed: \(seen)")
        let secondEnded = try #require(
            seen.firstIndex(of: "ended 2"),
            "the second client was still waiting at its prompt when the third was started: \(seen)")
        #expect(secondEnded < seen.firstIndex(of: "started 3")!, "the third client started first: \(seen)")
        #expect(
            await connection.waitUntilConnected(),
            "once the unanswered login runs out, a retry must still be able to get in"
        )
    }

    /// The window only bounds a login that never finishes. An attempt that got in before it closed
    /// is a working connection, and the window closing must not touch it.
    @Test(.timeLimit(.minutes(1)))
    func aLoginThatFinishedIsNotEndedWhenItsWindowCloses() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-login-window-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = try Self.securityKeyClient(in: root, connectingLaunches: [1])

        let clock = SidebarTestManualClock()
        let window = RemoteTmuxControlConnection.defaultTransportLoginWindow
        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "login-window-\(UUID().uuidString)@example.test"),
            sessionName: "dev",
            transportProfile: SelfAuthenticatingProfile(executable: client.path),
            transportLoginClock: clock
        )
        try connection.start()
        defer { connection.stop() }
        try #require(await connection.waitUntilConnected())

        connection.beginReconnecting()
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            connection.connectionState == .reconnecting && connection.isHoldingForTransportLogin
        }, "the second client's prompt never reached the connection")
        try #require(await waitForSleepers(clock, count: 1), "the login window was never armed")
        try Self.tap(2, in: root)
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            connection.connectionState == .connected
        })

        #expect(!connection.isHoldingForTransportLogin)
        #expect(clock.sleeperCount == 0, "reaching control mode must cancel the login window")
        clock.advance(by: window)
        #expect(connection.connectionState == .connected, "the closing window tore down a working connection")
        #expect(Self.launchCount(in: root) == 2, "the closing window started a retry over a working connection")
    }
}

/// The per-session attach waits a fixed time for each new mirror to publish a topology and drops the
/// ones that have not. A mirror whose transport is still logging in by itself is not dead, and
/// dropping it there kills the process the security-key tap is meant for. The barrier and the login
/// window run on one manual clock, so the test decides exactly when each passes.
@MainActor
@Suite(.serialized, .exclusiveAppContext) struct RemoteTmuxFirstAttachLoginBarrierTests {
    private typealias Fixture = RemoteTmuxReconnectAttemptTeardownTests
    private static let barrier: Duration = .seconds(15)

    /// One mirror on the per-session path whose transport prompts for a tap, with the prompt seen
    /// and the per-session readiness barrier started.
    @MainActor private struct PromptedMirror {
        let root: URL
        let windowId: UUID
        let manager: TabManager
        let controller: RemoteTmuxController
        let host: RemoteTmuxHost
        let connection: RemoteTmuxControlConnection
        let workspaceId: UUID
        let clock: SidebarTestManualClock
        let readiness: Task<RemoteTmuxController.MirrorReadiness, Never>
        let outcome: ReadinessOutcome

        func tearDown() {
            readiness.cancel()
            controller.detach(host: host, sessionName: "work")
            connection.stop()
            AppDelegate.shared?.discardMainWindowWithoutClosedHistory(windowId: windowId)
            try? FileManager.default.removeItem(at: root)
        }

        /// What the barrier decided, waited for with a bound so a barrier that never decides fails
        /// the test instead of hanging the host.
        func result() async throws -> RemoteTmuxController.MirrorReadiness {
            try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
                outcome.value != nil
            }, "the readiness barrier never decided")
            return try #require(outcome.value)
        }

        /// Moves the clock past the barrier and returns once the barrier is waiting on the login.
        func passTheBarrier() async throws {
            // The login window and the barrier.
            try #require(await waitForSleepers(clock, count: 2), "the barrier or the login window never started")
            clock.advance(by: barrier)
            // The barrier records this as it starts waiting on the hold, in the same main-actor turn
            // that registers the wait, and `remote.tmux.state` reports it. Seeing it means a tap from
            // here on is one the barrier is waiting for.
            try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
                connection.snapshot().recentEvents.contains("first-attach-deadline-waiting-for-login")
            }, "the barrier passed without waiting for the login")
        }
    }

    @MainActor private final class ReadinessOutcome {
        var value: RemoteTmuxController.MirrorReadiness?
    }

    private func promptedMirror() async throws -> PromptedMirror {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-barrier-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let client = try Fixture.securityKeyClient(in: root, connectingLaunches: [])

        let appDelegate = try #require(AppDelegate.shared)
        let windowId = appDelegate.createMainWindow(shouldActivate: false)
        let manager = try #require(appDelegate.tabManagerFor(windowId: windowId))
        let controller = RemoteTmuxController()
        let host = RemoteTmuxHost(destination: "barrier-\(UUID().uuidString)@example.test")
        let clock = SidebarTestManualClock()
        let connection = RemoteTmuxControlConnection(
            host: host, sessionName: "work",
            transportProfile: Fixture.SelfAuthenticatingProfile(executable: client.path),
            transportLoginClock: clock)
        try connection.start()
        let mirror = try #require(controller.createMirrorWorkspace(
            host: host, sessionName: "work", sessionId: nil, connection: connection,
            into: manager, select: false))
        let workspaceId = try #require(mirror.mirroredWorkspaceId)
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            connection.isHoldingForTransportLogin
        }, "the client's prompt never reached the connection")

        let outcome = ReadinessOutcome()
        let readiness = Task {
            let result = await controller.mirrorsWithPublishedTopology(
                host: host, workspaceIds: [workspaceId], in: manager,
                timeoutSeconds: Self.barrier.asSeconds, clock: clock)
            outcome.value = result
            return result
        }
        return PromptedMirror(
            root: root, windowId: windowId, manager: manager, controller: controller, host: host,
            connection: connection, workspaceId: workspaceId, clock: clock, readiness: readiness,
            outcome: outcome)
    }

    @Test(.timeLimit(.minutes(1)))
    func aTapAfterTheTopologyBarrierStillConnectsTheMirror() async throws {
        let mirror = try await promptedMirror()
        defer { mirror.tearDown() }
        try await mirror.passTheBarrier()

        try Fixture.tap(1, in: mirror.root)
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            mirror.connection.connectionState == .connected
        }, "the tapped login never reached control mode")
        // The fake transport sends no windows; stand in for the topology it would publish.
        mirror.connection.resolveInitialTopology(ready: true)

        let result = try await mirror.result()
        #expect(
            result.readyWorkspaceIds == [mirror.workspaceId],
            "the mirror whose login was tapped after the barrier must be kept"
        )
        #expect(Fixture.launchCount(in: mirror.root) == 1)
    }

    /// The wait is bounded by the login window: a login nobody answers still ends the attach, with
    /// the error that says the host wants a sign-in.
    @Test(.timeLimit(.minutes(1)))
    func anUnansweredLoginEndsTheAttachWhenItsWindowCloses() async throws {
        let mirror = try await promptedMirror()
        defer { mirror.tearDown() }
        try await mirror.passTheBarrier()

        mirror.clock.advance(by: RemoteTmuxControlConnection.defaultTransportLoginWindow - Self.barrier)
        let result = try await mirror.result()
        #expect(result.readyWorkspaceIds.isEmpty)
        #expect(result.awaitingCredentials, "the attach must report the sign-in, not an unreachable host")
        #expect(mirror.connection.connectionState == .ended)
        #expect(Fixture.launchCount(in: mirror.root) == 1, "a first attach must not retry")
    }

    /// A login that finished gets a fresh barrier to publish in, not an endless one: a mirror that
    /// reaches control mode and then sends nothing is still dropped.
    @Test(.timeLimit(.minutes(1)))
    func aLoginThatFinishedGetsOneMoreBarrierToPublish() async throws {
        let mirror = try await promptedMirror()
        defer { mirror.tearDown() }
        try await mirror.passTheBarrier()

        try Fixture.tap(1, in: mirror.root)
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            mirror.connection.connectionState == .connected
        })
        // The login window was cancelled by control mode, so the only sleeper left is the barrier.
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            mirror.clock.sleeperCount == 1
        }, "the barrier did not start over after the login finished")
        mirror.clock.advance(by: Self.barrier)

        let result = try await mirror.result()
        #expect(result.readyWorkspaceIds.isEmpty, "a mirror that never publishes must still be dropped")
    }

    /// A login that starts and finishes inside the first barrier gets a fresh one to publish in, the
    /// same as a login still running at the deadline. Without it, a login that reached control mode
    /// just before the deadline left the mirror only the remainder of the window to publish.
    @Test(.timeLimit(.minutes(1)))
    func aLoginThatFinishedBeforeTheBarrierStillGetsAFreshBarrier() async throws {
        let mirror = try await promptedMirror()
        defer { mirror.tearDown() }
        // The login window and the barrier are both running.
        try #require(await waitForSleepers(mirror.clock, count: 2), "the barrier or the login window never started")

        // The tap lands inside the first barrier.
        try Fixture.tap(1, in: mirror.root)
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            mirror.connection.connectionState == .connected
        }, "the tapped login never reached control mode")
        // Control mode cancelled the login window, so only the barrier is left.
        try #require(await waitForSleepers(mirror.clock, count: 1), "the login window outlived control mode")

        mirror.clock.advance(by: Self.barrier)
        // Either the barrier gave up, or it started over.
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            mirror.outcome.value != nil || mirror.clock.sleeperCount == 1
        }, "the barrier neither gave up nor started over")

        // The topology publishes after the first deadline.
        mirror.connection.resolveInitialTopology(ready: true)
        let result = try await mirror.result()
        #expect(
            result.readyWorkspaceIds == [mirror.workspaceId],
            "a mirror that publishes after a login finished inside the first barrier must be kept"
        )
    }

    /// The multiplexed attach has no fixed barrier. It ends a login that has been quiet for
    /// `QuietLimits.loggingIn`, measured from the transport's last output, and the prompt is output.
    /// So a hold can only be cut short there if that limit is the shorter of the two.
    @Test func theMultiplexedQuietLimitOutlastsTheLoginWindow() {
        #expect(
            RemoteTmuxAttachProgress.QuietLimits.standard.loggingIn
                > RemoteTmuxControlConnection.defaultTransportLoginWindow
        )
    }
}
