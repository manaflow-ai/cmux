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
            // The login window, the barrier and the barrier's ceiling.
            try #require(await waitForSleepers(clock, count: 3), "the barrier or the login window never started")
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
        // The caller's deferred teardown only exists once this returns, so until then each
        // resource is undone here if a later step throws.
        var undo: [() -> Void] = [{ try? FileManager.default.removeItem(at: root) }]
        do {
            let client = try Fixture.securityKeyClient(in: root, connectingLaunches: [])

            let appDelegate = try #require(AppDelegate.shared)
            let windowId = appDelegate.createMainWindow(shouldActivate: false)
            undo.append { AppDelegate.shared?.discardMainWindowWithoutClosedHistory(windowId: windowId) }
            let manager = try #require(appDelegate.tabManagerFor(windowId: windowId))
            let controller = RemoteTmuxController()
            let host = RemoteTmuxHost(destination: "barrier-\(UUID().uuidString)@example.test")
            let clock = SidebarTestManualClock()
            let connection = RemoteTmuxControlConnection(
                host: host, sessionName: "work",
                transportProfile: Fixture.SelfAuthenticatingProfile(executable: client.path),
                transportLoginClock: clock)
            try connection.start()
            undo.append { connection.stop() }
            let mirror = try #require(controller.createMirrorWorkspace(
                host: host, sessionName: "work", sessionId: nil, connection: connection,
                into: manager, select: false))
            undo.append { controller.detach(host: host, sessionName: "work") }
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
        } catch {
            undo.reversed().forEach { $0() }
            throw error
        }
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
        // The login window was cancelled by control mode, so the barrier and its ceiling are left.
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            mirror.clock.sleeperCount == 2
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
        // The login window, the barrier and the barrier's ceiling are all running.
        try #require(await waitForSleepers(mirror.clock, count: 3), "the barrier or the login window never started")

        // The tap lands inside the first barrier.
        try Fixture.tap(1, in: mirror.root)
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            mirror.connection.connectionState == .connected
        }, "the tapped login never reached control mode")
        // Control mode cancelled the login window, so only the barrier and its ceiling are left.
        try #require(await waitForSleepers(mirror.clock, count: 2), "the login window outlived control mode")

        mirror.clock.advance(by: Self.barrier)
        // Either the barrier gave up, or it started over.
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            mirror.outcome.value != nil || mirror.clock.sleeperCount == 2
        }, "the barrier neither gave up nor started over")

        // The topology publishes after the first deadline.
        mirror.connection.resolveInitialTopology(ready: true)
        let result = try await mirror.result()
        #expect(
            result.readyWorkspaceIds == [mirror.workspaceId],
            "a mirror that publishes after a login finished inside the first barrier must be kept"
        )
    }

    /// A connection a `remote.tmux.attach` launched can be picked up by a mirror while the attach
    /// still waits on it. Cancelling the attach then must not take the mirror's connection down.
    @Test(.timeLimit(.minutes(1)))
    func aCancelledAttachLeavesItsConnectionToAMirrorUsingIt() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-attach-mirror-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ssh = root.appendingPathComponent("ssh")
        try """
        #!/bin/sh
        case "$*" in
          *display-message*) printf '3.4\\n' ;;
        esac
        exit 0
        """.write(to: ssh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ssh.path)
        // The attach launches this through the host's broker: it prompts and waits for a tap.
        let client = try Fixture.securityKeyClient(in: root, connectingLaunches: [])

        let appDelegate = try #require(AppDelegate.shared)
        let windowId = appDelegate.createMainWindow(shouldActivate: false)
        defer { appDelegate.discardMainWindowWithoutClosedHistory(windowId: windowId) }
        let manager = try #require(appDelegate.tabManagerFor(windowId: windowId))
        let controller = RemoteTmuxController()
        let host = RemoteTmuxHost(
            destination: "attach-mirror-\(UUID().uuidString).test", transport: .et, transportPort: 2039,
            transportBroker: RemoteTmuxTransportBroker(executable: client.path))
        controller.transportRegistry.transports[host.connectionHash] =
            RemoteTmuxSSHTransport(host: host, sshExecutablePath: ssh.path)
        defer { controller.detach(host: host, sessionName: "work") }

        let attach = Task {
            try await controller.attachControlStreamWhenReady(
                host: host, sessionName: "work", clock: SidebarTestManualClock())
        }
        defer { attach.cancel() }
        // The attach records its wait on the connection in the same main-actor turn it registers it,
        // and `remote.tmux.state` reports the record.
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            controller.connection(host: host, sessionName: "work")?.snapshot().recentEvents
                .contains("control-attach-waiting waiters=1") == true
        }, "the attach never started waiting on the connection it launched")
        let launched = try #require(controller.connection(host: host, sessionName: "work"))
        defer { launched.stop() }
        _ = try #require(controller.createMirrorWorkspace(
            host: host, sessionName: "work", sessionId: nil, connection: launched,
            into: manager, select: false))

        attach.cancel()
        // The attach's result arrives after its cleanup, so these read the state it left.
        let result = await attach.result
        if case .success = result { Issue.record("a cancelled attach must not succeed") }
        #expect(launched.connectionState != .ended, "the cancelled attach stopped a connection a mirror was using")
        #expect(
            controller.connection(host: host, sessionName: "work") === launched,
            "the cancelled attach evicted a connection a mirror was using"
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

    /// The topology barrier restarts its deadline after every login, and a mirror whose connection
    /// keeps reconnecting prompts again on each attempt. The barrier still decides by the ceiling,
    /// so the empty workspace is cleaned up instead of waiting on logins forever.
    @Test(.timeLimit(.minutes(2)))
    func theTopologyBarrierDecidesByItsCeilingWhenLoginsKeepComing() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-barrier-ceiling-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // The first launch reaches control mode without publishing any window. Every reconnect
        // attempt after it prompts and waits for a tap.
        let client = try Fixture.securityKeyClient(in: root, connectingLaunches: [1])

        let appDelegate = try #require(AppDelegate.shared)
        let windowId = appDelegate.createMainWindow(shouldActivate: false)
        defer { AppDelegate.shared?.discardMainWindowWithoutClosedHistory(windowId: windowId) }
        let manager = try #require(appDelegate.tabManagerFor(windowId: windowId))
        let controller = RemoteTmuxController()
        let host = RemoteTmuxHost(destination: "barrier-ceiling-\(UUID().uuidString)@example.test")
        let loginClock = SidebarTestManualClock()
        let connection = RemoteTmuxControlConnection(
            host: host, sessionName: "work",
            transportProfile: Fixture.SelfAuthenticatingProfile(executable: client.path),
            transportLoginClock: loginClock)
        try connection.start()
        defer { connection.stop() }
        try #require(await connection.waitUntilConnected())
        let mirror = try #require(controller.createMirrorWorkspace(
            host: host, sessionName: "work", sessionId: nil, connection: connection,
            into: manager, select: false))
        let workspaceId = try #require(mirror.mirroredWorkspaceId)
        connection.beginReconnecting()
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            connection.connectionState == .reconnecting && connection.isHoldingForTransportLogin
        }, "the first reconnect attempt's prompt never reached the connection")

        let barrier = Duration.seconds(60)
        let barrierClock = SidebarTestManualClock()
        let outcome = ReadinessOutcomeBox()
        let readiness = Task {
            outcome.value = await controller.mirrorsWithPublishedTopology(
                host: host, workspaceIds: [workspaceId], in: manager,
                timeoutSeconds: barrier.asSeconds, clock: barrierClock)
        }
        defer { readiness.cancel() }
        // The barrier's deadline and its ceiling.
        try #require(await waitForSleepers(barrierClock, count: 2), "the barrier's deadline and ceiling never both started")
        barrierClock.advance(by: barrier)
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            connection.snapshot().recentEvents.contains("first-attach-deadline-waiting-for-login")
        }, "the barrier never waited for the login")

        // Nobody taps. The window closes and the next attempt starts a second hold.
        try #require(await waitForSleepers(loginClock, count: 1), "the login window was never armed")
        loginClock.advance(by: RemoteTmuxControlConnection.defaultTransportLoginWindow)
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            Fixture.launchCount(in: root) == 3 && connection.isHoldingForTransportLogin
        }, "the next reconnect attempt never prompted")
        #expect(outcome.value == nil, "the barrier decided before its ceiling")

        barrierClock.advance(by: RemoteTmuxController.controlAttachCeiling(deadline: barrier) - barrier)
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) { outcome.value != nil },
                     "the barrier was still waiting on logins past its ceiling")
        #expect(outcome.value?.readyWorkspaceIds.isEmpty == true, "a mirror with no windows counted as ready")
    }

    @MainActor private final class ReadinessOutcomeBox {
        var value: RemoteTmuxController.MirrorReadiness?
    }
}

/// `remote.tmux.attach` gives the whole attach one deadline, ssh preflight included. It must not run
/// out while the control connection's own login is still waiting for a tap, and it must still end
/// an attach whose preflight never answers.
@MainActor
@Suite(.serialized) struct RemoteTmuxControlAttachDeadlineTests {
    private typealias Fixture = RemoteTmuxReconnectAttemptTeardownTests

    @MainActor private final class Outcome {
        var result: Result<[String]?, any Error>?
    }

    private func writeSSH(_ body: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent("ssh")
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func startAttach(
        _ controller: RemoteTmuxController, host: RemoteTmuxHost, clock: SidebarTestManualClock
    ) -> (Task<Void, Never>, Outcome) {
        let outcome = Outcome()
        let task = Task {
            do {
                outcome.result = .success(try await controller.attachControlStreamWhenReady(
                    host: host, sessionName: "work", clock: clock))
            } catch {
                outcome.result = .failure(error)
            }
        }
        return (task, outcome)
    }

    @Test(.timeLimit(.minutes(1)))
    func aLoginStillRunningAtTheDeadlineKeepsTheAttach() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-attach-deadline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // The preflight answers at once: tmux 3.4, and the session exists.
        let ssh = try writeSSH("""
        case "$*" in
          *display-message*) printf '3.4\\n' ;;
        esac
        exit 0
        """, in: root)
        let client = try Fixture.securityKeyClient(in: root, connectingLaunches: [])

        let controller = RemoteTmuxController()
        let host = RemoteTmuxHost(destination: "attach-deadline-\(UUID().uuidString)@example.test")
        controller.transportRegistry.transports[host.connectionHash] =
            RemoteTmuxSSHTransport(host: host, sshExecutablePath: ssh.path)
        let clock = SidebarTestManualClock()
        let connection = RemoteTmuxControlConnection(
            host: host, sessionName: "work",
            transportProfile: Fixture.SelfAuthenticatingProfile(executable: client.path),
            transportLoginClock: clock)
        try connection.start()
        defer { connection.stop() }
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            connection.isHoldingForTransportLogin
        }, "the client's prompt never reached the connection")
        // The attach reuses this live connection instead of spawning its own.
        controller.cacheConnection(connection)

        let (task, outcome) = startAttach(controller, host: host, clock: clock)
        defer { task.cancel() }
        // The login window, the attach deadline and the attach ceiling.
        try #require(await waitForSleepers(clock, count: 3), "the attach deadline never started")
        // The deadline waits for a login only on the connection the attach acquired, which it does
        // once its preflight is done.
        try #require(await waitForControlAttachWaiters(1, on: connection),
                     "the attach never started waiting on the connection")
        clock.advance(by: RemoteTmuxController.controlAttachDeadline)
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            outcome.result != nil
                || connection.snapshot().recentEvents.contains("first-attach-deadline-waiting-for-login")
        }, "the deadline neither passed nor waited for the login")
        #expect(outcome.result == nil, "the attach ended while its login could still finish")

        try Fixture.tap(1, in: root)
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) { outcome.result != nil },
                     "the attach never finished after the tap")
        if case let .failure(error) = outcome.result {
            Issue.record("the tapped attach failed: \(error)")
        }
        #expect(connection.connectionState == .connected)
    }

    /// An attach that was cancelled while its ssh preflight was finishing must not go on to launch
    /// or replace a control connection: whoever cancelled it, the deadline included, has already
    /// been told it failed. The preflight succeeds; the cancellation lands after it returned and
    /// before the attach's own check, through the test seam that holds the attach in exactly that
    /// window. The cached connection has ended, so an attach that went ahead would replace it.
    @Test(.timeLimit(.minutes(1)))
    func aCancelledAttachLaunchesNothingAfterItsPreflightFinishes() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-attach-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ssh = try writeSSH("""
        case "$*" in
          *display-message*) printf '3.4\\n' ;;
        esac
        exit 0
        """, in: root)
        let exits = try writeSSH("exit 0", in: root.appendingPathComponent("exits", isDirectory: true)
            .createdForTest())
        let broker = try writeSSH("sleep 30 &\nwait $!", in: root.appendingPathComponent("broker", isDirectory: true)
            .createdForTest())

        let controller = RemoteTmuxController()
        let host = RemoteTmuxHost(
            destination: "attach-cancel-\(UUID().uuidString).test", transport: .et, transportPort: 2039,
            transportBroker: RemoteTmuxTransportBroker(executable: broker.path))
        controller.transportRegistry.transports[host.connectionHash] =
            RemoteTmuxSSHTransport(host: host, sshExecutablePath: ssh.path)
        // An ended connection for this host and session, which a launch would replace.
        let ended = RemoteTmuxControlConnection(
            host: host, sessionName: "work",
            transportProfile: Fixture.SelfAuthenticatingProfile(executable: exits.path))
        try ended.start()
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) { ended.exited })
        controller.cacheConnection(ended)

        let gate = PreflightGate()
        controller.afterControlAttachPreflightForTesting = { await gate.hold() }
        let clock = SidebarTestManualClock()
        let (task, outcome) = startAttach(controller, host: host, clock: clock)
        defer { task.cancel() }
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) { gate.isHolding },
                     "the preflight never finished")

        task.cancel()
        gate.release()

        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) { outcome.result != nil },
                     "the cancelled attach never finished")
        if case .success = outcome.result {
            Issue.record("a cancelled attach must not succeed")
        }
        // By identity: a launch that replaced `ended` and stayed cached would still count as a
        // cached connection for this host.
        #expect(
            controller.connection(host: host, sessionName: "work") === ended,
            "the cancelled attach went on to replace the cached connection with a new launch"
        )
    }

    /// Holds an attach after its preflight until the test lets it go.
    @MainActor private final class PreflightGate {
        private(set) var isHolding = false
        private var waiter: CheckedContinuation<Void, Never>?
        private var released = false

        func hold() async {
            isHolding = true
            guard !released else { return }
            await withCheckedContinuation { waiter = $0 }
        }

        func release() {
            released = true
            waiter?.resume()
            waiter = nil
        }
    }

    /// `attach` hands back a live connection it finds cached, and that connection belongs to
    /// whoever started it, another attach or a mirror. A cancelled attach that reused it must leave
    /// it running; only a connection the attach launched itself, or one that has ended, is its to
    /// stop.
    @Test(.timeLimit(.minutes(1)))
    func aCancelledAttachLeavesAConnectionItReusedRunning() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-attach-shared-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ssh = try writeSSH("""
        case "$*" in
          *display-message*) printf '3.4\\n' ;;
        esac
        exit 0
        """, in: root)
        let client = try Fixture.securityKeyClient(in: root, connectingLaunches: [])

        let controller = RemoteTmuxController()
        let host = RemoteTmuxHost(destination: "attach-shared-\(UUID().uuidString)@example.test")
        controller.transportRegistry.transports[host.connectionHash] =
            RemoteTmuxSSHTransport(host: host, sshExecutablePath: ssh.path)
        // Someone else's connection, still logging in.
        let shared = RemoteTmuxControlConnection(
            host: host, sessionName: "work",
            transportProfile: Fixture.SelfAuthenticatingProfile(executable: client.path),
            transportLoginClock: SidebarTestManualClock())
        try shared.start()
        defer { shared.stop() }
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            shared.isHoldingForTransportLogin
        }, "the shared connection's prompt never arrived")
        controller.cacheConnection(shared)

        let (task, outcome) = startAttach(controller, host: host, clock: SidebarTestManualClock())
        defer { task.cancel() }
        try #require(await waitForControlAttachWaiters(1, on: shared),
                     "the attach never started waiting on the shared connection")

        task.cancel()
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) { outcome.result != nil },
                     "the cancelled attach never finished")
        #expect(shared.connectionState != .ended, "the cancelled attach stopped a connection it only reused")
        #expect(
            controller.connection(host: host, sessionName: "work") === shared,
            "the cancelled attach evicted a connection it only reused"
        )
    }

    /// Waits for the attach's own record that `waiters` attaches are waiting on `connection`. The
    /// attach records it in the same main-actor turn it registers the wait, and `remote.tmux.state`
    /// reports it, so seeing it means the wait is in place.
    private func waitForControlAttachWaiters(
        _ waiters: Int, on connection: RemoteTmuxControlConnection
    ) async -> Bool {
        await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            connection.snapshot().recentEvents.contains("control-attach-waiting waiters=\(waiters)")
        }
    }

    /// Two `remote.tmux.attach` requests for one session share a connection: the first launches it
    /// and the second reuses it. Cancelling the first must leave the connection to the second,
    /// which then connects when the login is tapped.
    @Test(.timeLimit(.minutes(1)))
    func aCancelledAttachLeavesItsConnectionToAnotherAttachWaitingOnIt() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-attach-pair-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ssh = try writeSSH("""
        case "$*" in
          *display-message*) printf '3.4\\n' ;;
        esac
        exit 0
        """, in: root)
        // Launched through the host's broker: it prompts and waits for a tap.
        let client = try Fixture.securityKeyClient(in: root, connectingLaunches: [])

        let controller = RemoteTmuxController()
        let host = RemoteTmuxHost(
            destination: "attach-pair-\(UUID().uuidString).test", transport: .et, transportPort: 2039,
            transportBroker: RemoteTmuxTransportBroker(executable: client.path))
        controller.transportRegistry.transports[host.connectionHash] =
            RemoteTmuxSSHTransport(host: host, sshExecutablePath: ssh.path)
        defer { controller.connection(host: host, sessionName: "work")?.stop() }

        let (first, firstOutcome) = startAttach(controller, host: host, clock: SidebarTestManualClock())
        defer { first.cancel() }
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            controller.connection(host: host, sessionName: "work") != nil
        }, "the first attach never launched its connection")
        let launched = try #require(controller.connection(host: host, sessionName: "work"))
        try #require(await waitForControlAttachWaiters(1, on: launched),
                     "the first attach never started waiting on its connection")

        let (second, secondOutcome) = startAttach(controller, host: host, clock: SidebarTestManualClock())
        defer { second.cancel() }
        try #require(await waitForControlAttachWaiters(2, on: launched),
                     "the second attach never started waiting on the shared connection")

        first.cancel()
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) { firstOutcome.result != nil },
                     "the cancelled attach never finished")
        #expect(launched.connectionState != .ended, "the cancelled attach stopped a connection another attach waits on")
        #expect(
            controller.connection(host: host, sessionName: "work") === launched,
            "the cancelled attach evicted a connection another attach waits on"
        )

        // The tap fifo exists once the client has printed its prompt.
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            launched.isHoldingForTransportLogin
        }, "the shared connection's prompt never arrived")
        try Fixture.tap(1, in: root)
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) { secondOutcome.result != nil },
                     "the second attach never finished after the tap")
        if case let .failure(error) = secondOutcome.result {
            Issue.record("the attach still waiting failed: \(error)")
        }
        #expect(Fixture.launchCount(in: root) == 1, "the second attach launched its own connection")
    }

    /// A first attach whose login nobody answers ends when the login window closes. The host
    /// answered and wants a sign-in, so that is what the attach has to say, as a mirror's attach
    /// does, not that the host is unreachable.
    @Test(.timeLimit(.minutes(1)))
    func anUnansweredLoginEndsTheAttachWithTheSignInError() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-attach-unanswered-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ssh = try writeSSH("""
        case "$*" in
          *display-message*) printf '3.4\\n' ;;
        esac
        exit 0
        """, in: root)
        let client = try Fixture.securityKeyClient(in: root, connectingLaunches: [])

        let controller = RemoteTmuxController()
        let host = RemoteTmuxHost(destination: "attach-unanswered-\(UUID().uuidString)@example.test")
        controller.transportRegistry.transports[host.connectionHash] =
            RemoteTmuxSSHTransport(host: host, sshExecutablePath: ssh.path)
        let loginClock = SidebarTestManualClock()
        let connection = RemoteTmuxControlConnection(
            host: host, sessionName: "work",
            transportProfile: Fixture.SelfAuthenticatingProfile(executable: client.path),
            transportLoginClock: loginClock)
        try connection.start()
        defer { connection.stop() }
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            connection.isHoldingForTransportLogin
        }, "the client's prompt never reached the connection")
        controller.cacheConnection(connection)

        let (task, outcome) = startAttach(controller, host: host, clock: SidebarTestManualClock())
        defer { task.cancel() }
        try #require(await waitForControlAttachWaiters(1, on: connection),
                     "the attach never started waiting on the connection")

        // Nobody taps, and the window closes.
        try #require(await waitForSleepers(loginClock, count: 1), "the login window was never armed")
        loginClock.advance(by: RemoteTmuxControlConnection.defaultTransportLoginWindow)
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) { outcome.result != nil },
                     "the attach never finished after the login window closed")
        guard case let .failure(error) = outcome.result else {
            Issue.record("an unanswered login must not succeed")
            return
        }
        #expect(error as? RemoteTmuxError == .authenticationRequired(host.destination), "unexpected error: \(error)")
    }

    /// The deadline pauses for every login hold, and a reused connection that is reconnecting
    /// starts a new hold on each attempt. `cmux rpc` waits on a fixed budget, so the attach has to
    /// answer by its ceiling however many logins it sat through, or the client gives up first.
    @Test(.timeLimit(.minutes(1)))
    func anAttachOnAConnectionThatKeepsLoggingInAnswersByItsCeiling() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-attach-ceiling-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ssh = try writeSSH("""
        case "$*" in
          *display-message*) printf '3.4\\n' ;;
        esac
        exit 0
        """, in: root)
        // The first launch connects. Every reconnect attempt after it prompts and waits for a tap.
        let client = try Fixture.securityKeyClient(in: root, connectingLaunches: [1])

        let controller = RemoteTmuxController()
        let host = RemoteTmuxHost(destination: "attach-ceiling-\(UUID().uuidString)@example.test")
        controller.transportRegistry.transports[host.connectionHash] =
            RemoteTmuxSSHTransport(host: host, sshExecutablePath: ssh.path)
        let loginClock = SidebarTestManualClock()
        let connection = RemoteTmuxControlConnection(
            host: host, sessionName: "work",
            transportProfile: Fixture.SelfAuthenticatingProfile(executable: client.path),
            transportLoginClock: loginClock)
        try connection.start()
        defer { connection.stop() }
        try #require(await connection.waitUntilConnected())
        connection.beginReconnecting()
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            connection.connectionState == .reconnecting && connection.isHoldingForTransportLogin
        }, "the first reconnect attempt's prompt never reached the connection")
        controller.cacheConnection(connection)

        let attachClock = SidebarTestManualClock()
        let (task, outcome) = startAttach(controller, host: host, clock: attachClock)
        defer { task.cancel() }
        try #require(await waitForControlAttachWaiters(1, on: connection),
                     "the attach never started waiting on the connection")
        // The deadline and the ceiling were started with the attach. Both have to be armed before
        // the clock moves, or one would measure from a later virtual time than the test assumes.
        try #require(await waitForSleepers(attachClock, count: 2), "the attach deadline and ceiling never both started")
        attachClock.advance(by: RemoteTmuxController.controlAttachDeadline)
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            connection.snapshot().recentEvents.contains("first-attach-deadline-waiting-for-login")
        }, "the deadline never waited for the login")

        // Nobody taps. The window closes and the next attempt starts a second hold.
        try #require(await waitForSleepers(loginClock, count: 1), "the login window was never armed")
        loginClock.advance(by: RemoteTmuxControlConnection.defaultTransportLoginWindow)
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            Fixture.launchCount(in: root) == 3 && connection.isHoldingForTransportLogin
        }, "the next reconnect attempt never prompted")
        #expect(outcome.result == nil, "the attach gave up before its ceiling")

        attachClock.advance(by: RemoteTmuxController.controlAttachCeiling - RemoteTmuxController.controlAttachDeadline)
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) { outcome.result != nil },
                     "the attach was still waiting past its ceiling")
        guard case let .failure(error) = outcome.result else {
            Issue.record("an attach whose login never finished must not succeed")
            return
        }
        #expect(error is RemoteTmuxAttachDeadlineExceeded, "unexpected error: \(error)")
        #expect(connection.connectionState != .ended, "the attach stopped a connection it only reused")
    }

    @Test(.timeLimit(.minutes(1)))
    func aPreflightThatNeverAnswersStillEndsAtTheDeadline() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-attach-silent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // An ssh that never answers and ignores the polite signal, like a stuck proxy.
        let ssh = try writeSSH("trap '' TERM\nsleep 30 &\nwait $!", in: root)

        let controller = RemoteTmuxController()
        let host = RemoteTmuxHost(destination: "attach-silent-\(UUID().uuidString)@example.test")
        controller.transportRegistry.transports[host.connectionHash] =
            RemoteTmuxSSHTransport(host: host, sshExecutablePath: ssh.path)
        let clock = SidebarTestManualClock()

        let (task, outcome) = startAttach(controller, host: host, clock: clock)
        defer { task.cancel() }
        // The attach deadline and the attach ceiling.
        try #require(await waitForSleepers(clock, count: 2), "the attach deadline never started")
        clock.advance(by: RemoteTmuxController.controlAttachDeadline)
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) { outcome.result != nil },
                     "the attach outlived its deadline")
        guard case let .failure(error) = outcome.result else {
            Issue.record("a preflight that never answered must not succeed")
            return
        }
        #expect(error is RemoteTmuxAttachDeadlineExceeded, "unexpected error: \(error)")
    }

    /// The socket stops waiting for `remote.tmux.attach` only when the attach cannot answer, so its
    /// limit has to outlast the attach's own ceiling.
    @Test func theAttachSocketLimitOutlastsTheAttachCeiling() {
        #expect(
            TerminalController.remoteTmuxAttachSocketLimitSeconds
                > RemoteTmuxController.controlAttachCeiling.asSeconds
        )
    }

    /// A caller that cancels an attach wakes the deadline's own sleeps too, and they can answer
    /// before the attach has unwound. The attach was cancelled; it did not time out.
    @Test(.timeLimit(.minutes(1)))
    func aCancelledAttachDoesNotReportItsDeadline() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-attach-cancelled-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ssh = try writeSSH("trap '' TERM\nexec sleep 30", in: root)

        let controller = RemoteTmuxController()
        let host = RemoteTmuxHost(destination: "attach-cancelled-\(UUID().uuidString)@example.test")
        controller.transportRegistry.transports[host.connectionHash] =
            RemoteTmuxSSHTransport(host: host, sshExecutablePath: ssh.path)
        let clock = SidebarTestManualClock()

        let (task, outcome) = startAttach(controller, host: host, clock: clock)
        defer { task.cancel() }
        // The attach deadline and the attach ceiling.
        try #require(await waitForSleepers(clock, count: 2), "the attach deadline never started")
        task.cancel()
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) { outcome.result != nil },
                     "the cancelled attach never finished")
        guard case let .failure(error) = outcome.result else {
            Issue.record("a cancelled attach must not succeed")
            return
        }
        #expect(!(error is RemoteTmuxAttachDeadlineExceeded), "a cancelled attach reported a timeout: \(error)")
    }

    /// The deadline waits for a login only on the connection the attach acquired. While this
    /// attach's own preflight is stuck, another attach's login on the cached connection is no
    /// reason to keep waiting.
    @Test(.timeLimit(.minutes(1)))
    func aStuckPreflightIsNotKeptWaitingByAnotherAttachsLogin() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-attach-unjoined-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ssh = try writeSSH("trap '' TERM\nexec sleep 30", in: root)
        let client = try Fixture.securityKeyClient(in: root, connectingLaunches: [])

        let controller = RemoteTmuxController()
        let host = RemoteTmuxHost(destination: "attach-unjoined-\(UUID().uuidString)@example.test")
        controller.transportRegistry.transports[host.connectionHash] =
            RemoteTmuxSSHTransport(host: host, sshExecutablePath: ssh.path)
        // Another attach's connection, waiting for its tap.
        let other = RemoteTmuxControlConnection(
            host: host, sessionName: "work",
            transportProfile: Fixture.SelfAuthenticatingProfile(executable: client.path),
            transportLoginClock: SidebarTestManualClock())
        try other.start()
        defer { other.stop() }
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            other.isHoldingForTransportLogin
        }, "the other connection's prompt never arrived")
        controller.cacheConnection(other)

        let clock = SidebarTestManualClock()
        let (task, outcome) = startAttach(controller, host: host, clock: clock)
        defer { task.cancel() }
        // The attach deadline and the attach ceiling.
        try #require(await waitForSleepers(clock, count: 2), "the attach deadline never started")
        clock.advance(by: RemoteTmuxController.controlAttachDeadline)
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) { outcome.result != nil },
                     "the stuck preflight waited on a login it never joined")
        guard case let .failure(error) = outcome.result else {
            Issue.record("a preflight that never answered must not succeed")
            return
        }
        #expect(error is RemoteTmuxAttachDeadlineExceeded, "unexpected error: \(error)")
    }

    /// A preflight ssh that has exited can leave a process holding its output open. Cancelling the
    /// attach has to end it then too, or the attach, and the socket call waiting on it, never return.
    @Test(.timeLimit(.minutes(1)))
    func aCancelledAttachEndsWhileALeftoverProcessHoldsThePreflightOutput() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-attach-leftover-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pidFile = root.appendingPathComponent("ssh.pid")
        let leftoverFile = root.appendingPathComponent("leftover.pid")
        // Answers the version check, leaves a child holding stdout and stderr, and exits.
        let ssh = try writeSSH("""
        echo $$ > '\(pidFile.path)'
        sleep 30 &
        echo $! > '\(leftoverFile.path)'
        printf '3.4\\n'
        exit 0
        """, in: root)
        defer {
            if let text = try? String(contentsOf: leftoverFile, encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }

        let controller = RemoteTmuxController()
        let host = RemoteTmuxHost(destination: "attach-leftover-\(UUID().uuidString)@example.test")
        controller.transportRegistry.transports[host.connectionHash] =
            RemoteTmuxSSHTransport(host: host, sshExecutablePath: ssh.path)

        let (task, outcome) = startAttach(controller, host: host, clock: SidebarTestManualClock())
        defer { task.cancel() }
        // The ssh has exited and been reaped; only the leftover child keeps its output open.
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            guard let text = try? String(contentsOf: pidFile, encoding: .utf8),
                  let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
            return Darwin.kill(pid, 0) != 0 && errno == ESRCH
        }, "the preflight ssh never exited")

        task.cancel()
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) { outcome.result != nil },
                     "the cancelled attach waited on output a leftover process held open")
        if case .success = outcome.result {
            Issue.record("a cancelled attach must not succeed")
        }
    }

    /// Two attaches share a connection the first launched. Once both are cancelled, no attach
    /// completed on it and no mirror uses it, so nothing owns it and it has to stop.
    @Test(.timeLimit(.minutes(1)))
    func aConnectionLeftByTwoCancelledAttachesIsStopped() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-attach-orphan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ssh = try writeSSH("""
        case "$*" in
          *display-message*) printf '3.4\\n' ;;
        esac
        exit 0
        """, in: root)
        let client = try Fixture.securityKeyClient(in: root, connectingLaunches: [])

        let controller = RemoteTmuxController()
        let host = RemoteTmuxHost(
            destination: "attach-orphan-\(UUID().uuidString).test", transport: .et, transportPort: 2039,
            transportBroker: RemoteTmuxTransportBroker(executable: client.path))
        controller.transportRegistry.transports[host.connectionHash] =
            RemoteTmuxSSHTransport(host: host, sshExecutablePath: ssh.path)
        defer { controller.connection(host: host, sessionName: "work")?.stop() }

        let (first, firstOutcome) = startAttach(controller, host: host, clock: SidebarTestManualClock())
        defer { first.cancel() }
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            controller.connection(host: host, sessionName: "work") != nil
        }, "the first attach never launched its connection")
        let launched = try #require(controller.connection(host: host, sessionName: "work"))
        defer { launched.stop() }
        try #require(await waitForControlAttachWaiters(1, on: launched),
                     "the first attach never started waiting on its connection")
        let (second, secondOutcome) = startAttach(controller, host: host, clock: SidebarTestManualClock())
        defer { second.cancel() }
        try #require(await waitForControlAttachWaiters(2, on: launched),
                     "the second attach never started waiting on the shared connection")

        first.cancel()
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) { firstOutcome.result != nil },
                     "the first cancelled attach never finished")
        #expect(launched.connectionState != .ended, "the first cancel stopped a connection the second still waits on")

        second.cancel()
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) { secondOutcome.result != nil },
                     "the second cancelled attach never finished")
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            launched.connectionState == .ended
        }, "a connection no attach completed on and no mirror uses kept running")
        #expect(
            controller.connection(host: host, sessionName: "work") == nil,
            "the ownerless connection stayed cached"
        )
    }
}

private extension URL {
    /// Creates this directory and returns it, for tests that keep each fake executable apart.
    func createdForTest() throws -> URL {
        try FileManager.default.createDirectory(at: self, withIntermediateDirectories: true)
        return self
    }
}
