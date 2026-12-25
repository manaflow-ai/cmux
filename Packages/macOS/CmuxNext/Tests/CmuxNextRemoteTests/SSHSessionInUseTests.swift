@testable import CmuxNextRemote
import Testing

/// A link whose session on the machine is owned by another cmux daemon (the
/// machine's own app or a Chief brain holds `main`) fails the same way on
/// every try: the app says so and waits for Reconnect instead of redialing
/// every 30 seconds.
@Suite struct SSHSessionInUseTests {
    /// What `cmux-tui remote connect` prints when the machine's mux owner
    /// exits on an owned session (cmux-tui `wait_for_detached_socket`).
    static let stderr = """
        cmux-tui: remote mux owner exited exit status: 1: this session on the machine is in use by another cmux daemon \
        (workspace session is already owned by another daemon: /s/main-1f.lock); connect with another session name \
        (--session NAME); inspect /h/daemon.log
        cmux-tui: all remote route candidates failed: ssh://box: link closed during handshake
        """

    @Test func theLinkFailureNamesTheSessionInUse() throws {
        let failure = try #require(SSHFailure.classifyLink(stderr: Self.stderr))
        #expect(failure.message.contains("in use by another cmux daemon"))
        #expect(SSHLinkError.ssh(failure).waitsForUser)
    }

    @Test func theOlderRemoteDaemonWordingIsAlsoSessionInUse() throws {
        let failure = try #require(SSHFailure.classifyLink(stderr: "cmux-tui: workspace session is already owned by another daemon: /home/tiny/lock"))
        #expect(failure.kind == .sessionInUse)
        #expect(failure.message.contains("already owned by another daemon"))
    }

    @Test func onlyTheRemoteCommandsOwnExitCountsAsARemoteFailure() {
        func ended(_ status: Int) -> String {
            "all remote route candidates failed: ssh://box: link transport failed: the ssh link ended (ssh exit \(status))"
        }
        #expect(SSHFailure.remoteCommandFailed(ended(1)))
        for status in [0, 126, 127, 255] { #expect(!SSHFailure.remoteCommandFailed(ended(status)), "\(status)") }
        #expect(!SSHFailure.remoteCommandFailed("ssh: connect to host box port 22: Connection refused"))
    }

    /// The link's stderr spans every redial: a dial that failed while the machine booted, or before an
    /// update, says nothing about why its cmux-tui ended the last one.
    @Test func aRemoteFailureIsReadFromTheLastDialsOnly() {
        let refused = "ssh: connect to host box port 22: Connection refused"
        let ended = "remote connect: the ssh link ended (ssh exit 1); redialing"
        let booted = SSHFailure.classifyRemoteCommand(
            stderr: [refused, "remote connect: \(refused); redialing", "cmux-tui: cannot open the session db", ended].joined(separator: "\n"), reason: "ssh exit 1")
        #expect(booted == .remoteFailed("cmux-tui: cannot open the session db"))
        let inUse = "cmux-tui: this session on the machine is in use by another cmux daemon"
        #expect(SSHFailure.classifyRemoteCommand(stderr: [refused, inUse, ended].joined(separator: "\n"), reason: "ssh exit 1").kind == .sessionInUse)
        let updated = SSHFailure.classifyRemoteCommand(stderr: [inUse, ended, "cmux-tui: no space left", ended].joined(separator: "\n"), reason: "ssh exit 1")
        #expect(updated == .remoteFailed("cmux-tui: no space left"))
        #expect(SSHFailure.classifyRemoteCommand(stderr: ended, reason: "ssh exit 1") == .remoteFailed("ssh exit 1"))
        // The link names a failed dial at most every few seconds: two dials here end before the next line.
        let passed = SSHFailure.classifyRemoteCommand(stderr: [inUse, "cmux-tui: no space left"].joined(separator: "\n"), reason: "ssh exit 1")
        #expect(passed == .remoteFailed("cmux-tui: no space left"), "an earlier dial's session in use stops the redialing")
        let again = SSHFailure.classifyRemoteCommand(stderr: [inUse, "cmux-tui: no space left", inUse].joined(separator: "\n"), reason: "ssh exit 1")
        #expect(again.kind == .sessionInUse)
    }

    /// A cmux-tui with no `acp` command runs no agent daemon, so an update has none to lose; any
    /// other failed answer stays unreadable and leaves the machine to the person.
    @Test func aBuildOlderThanTheAgentDaemonMayBeUpdated() {
        #expect(RemoteAgentDaemonStatus.predatesAgentDaemon(#"{"code":"usage.invalid","message":"unknown resource scope \"acp\".","retryable":false}"#))
        #expect(!RemoteAgentDaemonStatus.predatesAgentDaemon("bash: cmux-tui: Permission denied"))
        #expect(!RemoteAgentDaemonStatus.predatesAgentDaemon(""))
    }

    @Test func theMachineWaitsForReconnectNotATimerOrANetworkChange() throws {
        let failure = try #require(SSHFailure.classifyLink(stderr: Self.stderr))
        var machine = SSHConnectionMachine()
        machine.handle(.connect)
        machine.handle(.failed(failure))
        guard case .failed(let text) = machine.status else {
            Issue.record("status is \(machine.status), not failed")
            return
        }
        #expect(text.contains("--session"))
        #expect(!machine.mayAttempt)
        machine.handle(.wake(.networkChanged))
        #expect(!machine.mayAttempt)
        machine.handle(.wake(.appActivated))
        #expect(!machine.mayAttempt)
        machine.handle(.wake(.user))
        #expect(machine.mayAttempt)
    }

    @Test func anotherRemoteFailureStillRetries() throws {
        let failure = try #require(SSHFailure.classifyLink(stderr: "cmux-tui: link closed during handshake"))
        var machine = SSHConnectionMachine()
        machine.handle(.connect)
        machine.handle(.failed(failure))
        #expect(machine.mayAttempt)
        #expect(!SSHLinkError.ssh(failure).waitsForUser)
    }

    @Test func anUnreachableFailureCanStartAnotherAttemptAfterRetry() throws {
        let failure = SSHFailure.unreachable("nohost.invalid")
        var machine = SSHConnectionMachine()
        machine.handle(.connect)
        machine.handle(.failed(failure))
        #expect(machine.status == .unreachable("nohost.invalid"))
        #expect(machine.mayAttempt)
        machine.handle(.connect)
        #expect(machine.status == .connecting)
        #expect(machine.mayAttempt)
    }

    @Test func anAutomaticAttemptReopensTheGateAfterTransportFailure() {
        var machine = SSHConnectionMachine()
        machine.handle(.connect)
        machine.handle(.failed(.unreachable("nohost.invalid")))
        machine.handle(.attemptStarted)
        #expect(machine.status == .connecting)
    }

    @Test func anAutomaticAttemptDoesNotReopenAnAuthFailureGate() {
        var machine = SSHConnectionMachine()
        machine.handle(.connect)
        machine.handle(.failed(.authFailed("denied")))
        machine.handle(.attemptStarted)
        #expect(machine.status == .authFailed("denied"))
        #expect(!machine.mayAttempt)
    }

    @Test func userRetryLeavesARecoverableFailureForTheNewAttempt() {
        var machine = SSHConnectionMachine()
        machine.handle(.connect)
        machine.handle(.failed(.authFailed("denied")))
        machine.handle(.wake(.user))
        #expect(machine.status == .connecting)
        #expect(machine.mayAttempt)
    }
}
