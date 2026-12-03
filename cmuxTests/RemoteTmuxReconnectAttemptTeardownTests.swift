import CmuxFoundation
import Darwin
import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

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
            transportProfile: SelfAuthenticatingProfile(executable: client.path)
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
            transportProfile: SelfAuthenticatingProfile(executable: client.path)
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
        #expect(mkfifo(eventsURL.path, 0o600) == 0)

        // The first client reaches control mode. The second prints a prompt and waits, the way a
        // client does when its sign-in has lapsed, and nobody answers it. The third gets straight
        // in, as a new connection does once something else has signed in to the host. Each reports
        // when it starts and when it is signalled to stop. Closing its stdin does not end it, as it
        // does not end a real one.
        let clientURL = root.appendingPathComponent("client")
        try """
        #!/bin/sh
        echo launch >> '\(countURL.path)'
        launches=$(wc -l < '\(countURL.path)' | tr -d ' ')
        trap 'echo "ended $launches" > '\\''\(eventsURL.path)'\\''; exit 0' TERM
        echo "started $launches" > '\(eventsURL.path)'
        if [ "$launches" -eq 2 ]; then
          printf 'Passcode: '
        else
          printf '\\033P1000p%%begin 1 1 0\\n%%end 1 1 0\\n'
        fi
        sleep 60 &
        wait $!
        echo "ended $launches" > '\(eventsURL.path)'
        """.write(to: clientURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: clientURL.path)

        // Read-write, so the fifo stays open between one client's report and the next.
        let events = try FileHandle(forUpdating: eventsURL)
        defer { try? events.close() }

        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "attempt-\(UUID().uuidString)@example.test"),
            sessionName: "dev",
            transportProfile: SelfAuthenticatingProfile(executable: clientURL.path)
        )
        // Short, so the unanswered login runs out inside the test.
        connection.transportLoginWindow = .milliseconds(500)
        try connection.start()
        defer { connection.stop() }
        try #require(await connection.waitUntilConnected())

        connection.beginReconnecting()

        // A connection that never starts the third client must fail the test, not hang it. The
        // fifo is open read-write here, so the test can end its own read.
        let deadline = Task {
            try await Task.sleep(for: .seconds(30))
            events.write(Data("deadline\n".utf8))
        }
        defer { deadline.cancel() }
        var seen: [String] = []
        for try await line in events.bytes.lines {
            seen.append(line)
            if line == "started 3" || line == "deadline" { break }
        }
        try #require(seen.contains("started 3"), "no retry was started after the login window closed: \(seen)")

        let secondEnded = seen.firstIndex(of: "ended 2")
        #expect(
            secondEnded != nil,
            "the second client was still waiting at its prompt when the third was started: \(seen)"
        )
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

        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "login-window-\(UUID().uuidString)@example.test"),
            sessionName: "dev",
            transportProfile: SelfAuthenticatingProfile(executable: client.path)
        )
        connection.transportLoginWindow = .seconds(2)
        try connection.start()
        defer { connection.stop() }
        try #require(await connection.waitUntilConnected())

        connection.beginReconnecting()
        let prompted = await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            connection.connectionState == .reconnecting && connection.isAwaitingCredentials
        }
        try #require(prompted, "the second client's prompt never reached the connection")
        try Self.tap(2, in: root)
        try #require(await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            connection.connectionState == .connected
        })

        try await Task.sleep(for: .seconds(3))
        await AppKitTestEventPump().drain()
        #expect(connection.connectionState == .connected, "the closing window tore down a working connection")
        #expect(Self.launchCount(in: root) == 2, "the closing window started a retry over a working connection")
    }
}

/// The per-session attach waits a fixed time for each new mirror to publish a topology and drops the
/// ones that have not. A mirror whose transport is still logging in by itself is not dead, and
/// dropping it there kills the process the security-key tap is meant for.
@MainActor
@Suite(.serialized, .exclusiveAppContext) struct RemoteTmuxFirstAttachLoginBarrierTests {
    private typealias Fixture = RemoteTmuxReconnectAttemptTeardownTests

    @Test(.timeLimit(.minutes(1)))
    func aTapAfterTheTopologyBarrierStillConnectsTheMirror() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-barrier-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = try Fixture.securityKeyClient(in: root, connectingLaunches: [])

        let appDelegate = try #require(AppDelegate.shared)
        let windowId = appDelegate.createMainWindow(shouldActivate: false)
        defer { appDelegate.discardMainWindowWithoutClosedHistory(windowId: windowId) }
        let manager = try #require(appDelegate.tabManagerFor(windowId: windowId))
        let controller = RemoteTmuxController()
        let host = RemoteTmuxHost(destination: "barrier-\(UUID().uuidString)@example.test")
        let connection = RemoteTmuxControlConnection(
            host: host, sessionName: "work",
            transportProfile: Fixture.SelfAuthenticatingProfile(executable: client.path))
        try connection.start()
        defer { connection.stop() }
        let mirror = try #require(controller.createMirrorWorkspace(
            host: host, sessionName: "work", sessionId: nil, connection: connection,
            into: manager, select: false))
        defer { controller.detach(host: host, sessionName: "work") }
        let workspaceId = try #require(mirror.mirroredWorkspaceId)

        let prompted = await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            connection.isAwaitingCredentials
        }
        try #require(prompted, "the client's prompt never reached the connection")

        let readiness = Task {
            await controller.mirrorsWithPublishedTopology(
                host: host, workspaceIds: [workspaceId], in: manager, timeoutSeconds: 0.2)
        }
        // Past the barrier, then the tap.
        try await Task.sleep(for: .milliseconds(600))
        try Fixture.tap(1, in: root)
        let connected = await AppKitTestEventPump().waitUntil(timeout: .seconds(20)) {
            connection.connectionState == .connected || connection.connectionState == .ended
        }
        #expect(connected)
        // The fake transport sends no windows; stand in for the topology it would publish.
        if connection.connectionState == .connected { connection.resolveInitialTopology(ready: true) }

        let result = await readiness.value
        #expect(
            result.readyWorkspaceIds == [workspaceId],
            "the mirror whose login was tapped after the barrier must be kept"
        )
        #expect(Fixture.launchCount(in: root) == 1)
    }
}
