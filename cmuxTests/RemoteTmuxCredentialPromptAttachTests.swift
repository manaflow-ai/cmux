import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// A transport that authenticates itself does not fail when it needs a passcode. It prints a prompt
/// and waits. cmux spawns it with pipes, so the prompt has nowhere to go, and the bytes land in the
/// stream ahead of control mode.
///
/// Read as a reachability problem, that attach reported "could not mirror any tmux session" and sent
/// the user to check their network instead of their second factor. Three earlier attempts at this
/// check never fired, each for a reason these tests now pin:
///
/// - the pre-control buffer only filled while reconnecting, so on a first attach it was always empty;
/// - `feed` emits on a newline, so a bare `Passcode: ` sat in the parser and was never delivered;
/// - by the time a caller gave up waiting the connection was already gone, so asking it what happened
///   returned nothing.
@MainActor
struct RemoteTmuxCredentialPromptAttachTests {
    private func brokeredConnection() -> RemoteTmuxControlConnection {
        RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "user@host", transport: .et, transportPort: 2039),
            sessionName: "work"
        )
    }

    /// A first attach, which is the case that was broken: nothing has reconnected, so a check gated on
    /// reconnecting cannot see these bytes.
    @Test func aPromptOnAFirstAttachIsRecognised() {
        let connection = brokeredConnection()
        connection.ingest(Data("(host) two-factor login for someone\n\nEnter a passcode:\n".utf8))
        #expect(
            connection.isAwaitingCredentials,
            "a prompt before control mode on a first attach is a login, not an unreachable host"
        )
    }

    /// The real shape. A prompt is written without a newline precisely because it is waiting to be
    /// answered, and the parser only emits a message when it sees one — so this arrives nowhere unless
    /// the unterminated tail is part of the classification.
    @Test func anUnterminatedPromptIsRecognised() {
        let connection = brokeredConnection()
        connection.ingest(Data("Passcode: ".utf8))
        #expect(
            connection.isAwaitingCredentials,
            "a prompt with no trailing newline is the only shape a real one has"
        )
    }

    /// A prompt on a first attach ends the attach's wait at once. Nothing else arrives until the
    /// prompt is answered, and nothing in the stream can answer it, so waiting out the deadline only
    /// delays the error. A transport that reconnects by itself must also not retry: each attempt is a
    /// new connection that asks again.
    @Test func aPromptOnAFirstAttachEndsTheWaitWithoutRetrying() {
        let connection = brokeredConnection()
        connection.ingest(Data("Passcode: ".utf8))
        #expect(connection.initialTopologyState == .failed, "the attach must learn now, not at its deadline")
        #expect(connection.connectionState == .ended, "a retry would open another connection that prompts again")
        #expect(connection.isAwaitingCredentials, "the error must still say the host wants a sign-in")
    }

    /// Over ssh the connection parks for the sign-in, and the attach still learns at once.
    @Test func aPromptOnAFirstSSHAttachEndsTheWait() {
        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "user@host"),
            sessionName: "work"
        )
        defer { connection.stop() }
        connection.ingest(Data("Password: ".utf8))
        #expect(connection.initialTopologyState == .failed, "the attach must learn now, not at its deadline")
        #expect(connection.isAwaitingCredentials)
    }

    /// A prompt from an attempt the master already refused is not a login either. The sign-in would
    /// be refused by the same busy master, sign in on a connection of its own and exit, and the
    /// next attempt would prompt again.
    @Test func aPromptAfterTheMasterRefusedTheSessionDoesNotParkForASignIn() {
        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "user@host"),
            sessionName: "work"
        )
        defer { connection.stop() }
        connection.appendStderr(
            "mux_client_request_session: session request failed: Session open refused by peer\n")
        connection.ingest(Data("Password: ".utf8))
        #expect(!connection.isAwaitingCredentials)
        #expect(connection.connectionState == .ended, "a refused first attach ends instead of waiting at the prompt")
    }

    @Test func refusalEvidenceSurvivesStderrTrimming() {
        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "user@host"),
            sessionName: "work"
        )
        defer { connection.stop() }
        connection.appendStderr(
            "mux_client_request_session: session request failed: Session open refused by peer\n"
                + String(repeating: "noise\n", count: 2_000)
        )
        connection.ingest(Data("Password: ".utf8))
        #expect(!connection.isAwaitingCredentials)
        #expect(connection.connectionState == .ended)
    }

    /// The two pipes are read by separate tasks, so the prompt on stdout can be read before the
    /// refusal ssh wrote to stderr first. Here the refusal is already in the stderr pipe and the
    /// prompt is delivered before the stderr reader has run.
    @Test func aPromptReadBeforeTheRefusalOnStderrDoesNotParkForASignIn() async {
        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "user@host"),
            sessionName: "work"
        )
        let stderr = Pipe()
        defer {
            connection.stop()
            try? stderr.fileHandleForWriting.close()
        }
        stderr.fileHandleForWriting.write(Data(
            "mux_client_request_session: session request failed: Session open refused by peer\n".utf8))
        connection.consumeStderr(from: Self.stderrReader(stderr))

        connection.ingest(Data("Password: ".utf8))
        await connection.credentialPromptCheck?.value

        #expect(!connection.isAwaitingCredentials)
        #expect(connection.connectionState == .ended, "a refused first attach ends instead of waiting at the prompt")
    }

    /// With nothing on stderr, a prompt still parks for the sign-in and ends the attach's wait.
    @Test func aPlainPromptWithStderrOpenStillParksForASignIn() async {
        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "user@host"),
            sessionName: "work"
        )
        let stderr = Pipe()
        defer {
            connection.stop()
            try? stderr.fileHandleForWriting.close()
        }
        connection.consumeStderr(from: Self.stderrReader(stderr))

        connection.ingest(Data("Password: ".utf8))
        await connection.credentialPromptCheck?.value

        #expect(connection.isAwaitingCredentials)
        #expect(connection.initialTopologyState == .failed)
    }

    /// `stop()` publishes the sign-in verdict before it detaches, and it can run after the prompt was
    /// read on stdout but before the stderr reader delivered the refusal ssh wrote first. The host
    /// keeps a published verdict until a mirror connects, so a sign-in published here would make
    /// later failures on the host report a login instead of the refusal.
    @Test func aTeardownBeforeTheRefusalIsReadPublishesNoSignIn() {
        let host = RemoteTmuxHost(destination: "user@host")
        let view = RemoteTmuxViewConnection(host: host, ownerId: "test-owner")
        var published = false
        view.onAwaitingCredentials = { published = true }
        let connection = RemoteTmuxControlConnection(host: host, sessionName: "work")
        let stderr = Pipe()
        defer { try? stderr.fileHandleForWriting.close() }
        stderr.fileHandleForWriting.write(Data(
            "mux_client_request_session: session request failed: Session open refused by peer\n".utf8))
        connection.consumeStderr(from: Self.stderrReader(stderr))
        view.connection = connection

        // Nothing here yields the main actor, so the stderr reader cannot deliver the refusal
        // before `stop()` runs.
        connection.ingest(Data("Password: ".utf8))
        #expect(connection.credentialPromptCheck != nil, "the decision is still waiting for stderr")
        view.stop()

        #expect(!published, "an undecided prompt published a sign-in for an attempt the master refused")
    }

    /// Once the stderr check decides a prompt is a real one, a teardown still publishes it.
    @Test func aTeardownAfterAPlainPromptIsDecidedPublishesTheSignIn() async {
        let host = RemoteTmuxHost(destination: "user@host")
        let view = RemoteTmuxViewConnection(host: host, ownerId: "test-owner")
        var published = false
        view.onAwaitingCredentials = { published = true }
        let connection = RemoteTmuxControlConnection(host: host, sessionName: "work")
        let stderr = Pipe()
        defer { try? stderr.fileHandleForWriting.close() }
        connection.consumeStderr(from: Self.stderrReader(stderr))
        view.connection = connection

        connection.ingest(Data("Password: ".utf8))
        await connection.credentialPromptCheck?.value
        view.stop()

        #expect(published)
    }

    /// A refused first attach that then sits on a prompt must end, the way a refused first attach
    /// that exits already ends. Neither parked nor ended, it waited with a live process and nothing
    /// to move it on.
    @Test func aRefusedFirstAttachWaitingAtAPromptEnds() async throws {
        let transport = try ScriptedTransport(attempts: [.refusedAtPrompt])
        defer { transport.remove() }
        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "user@host"), sessionName: "work", transportProfile: transport)
        defer { connection.stop() }
        let states = Self.stateChanges(of: connection)
        var exits = 0
        let exitToken = connection.addObserver(onExit: { exits += 1 })

        try connection.start()

        #expect(await Self.awaitState(.ended, in: states.stream), "the attempt was left waiting at the prompt")
        #expect(connection.process == nil, "the process waiting at the prompt must be torn down")
        #expect(exits == 1, "the attach's caller learns the connection ended")
        #expect(!connection.isAwaitingCredentials)
        #expect(!connection.awaitingInteractiveAuth)
        connection.removeObserver(states.token)
        connection.removeObserver(exitToken)
    }

    /// A refused reconnect attempt that sits on a prompt must be torn down and retried, so the next
    /// attempt can attach once the master is free.
    @Test func aRefusedReconnectAttemptWaitingAtAPromptRetries() async throws {
        let transport = try ScriptedTransport(attempts: [.attachThenExit, .refusedAtPrompt, .attach])
        defer { transport.remove() }
        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "user@host"), sessionName: "work", transportProfile: transport)
        defer { connection.stop() }
        let states = Self.stateChanges(of: connection)

        try connection.start()

        #expect(await Self.awaitState(.connected, in: states.stream, occurrence: 2),
                "attempts started: \(transport.attemptsStarted)")
        #expect(transport.attemptsStarted == 3)
        #expect(!connection.awaitingInteractiveAuth)
        connection.removeObserver(states.token)
    }

    private static func stateChanges(
        of connection: RemoteTmuxControlConnection
    ) -> (stream: AsyncStream<RemoteTmuxControlConnection.ConnectionState>,
          token: RemoteTmuxControlConnection.ObserverToken) {
        let (stream, continuation) = AsyncStream<RemoteTmuxControlConnection.ConnectionState>.makeStream()
        let token = connection.addObserver(onConnectionStateChanged: { continuation.yield($0) })
        return (stream, token)
    }

    /// Waits for the `occurrence`-th change to `target`. The 20-second limit only bounds a failing
    /// run; a passing run returns on the state change itself.
    private static func awaitState(
        _ target: RemoteTmuxControlConnection.ConnectionState,
        in stream: AsyncStream<RemoteTmuxControlConnection.ConnectionState>,
        occurrence: Int = 1
    ) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var seen = 0
                for await state in stream where state == target {
                    seen += 1
                    if seen == occurrence { return true }
                }
                return false
            }
            group.addTask {
                try? await ContinuousClock().sleep(for: .seconds(20))
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    private static func stderrReader(_ pipe: Pipe) -> RemoteTmuxProcessOutputReader {
        let reader = RemoteTmuxProcessOutputReader(
            label: "remote-tmux-credential-prompt-test-stderr",
            maxPendingChunks: 16,
            maxPendingBytes: 1 << 16,
            onOverflow: {}
        )
        reader.attach(to: pipe.fileHandleForReading)
        return reader
    }

    /// Ordinary remote noise must not be read as a login. A host that prints a banner and then works
    /// has to attach, and a false positive here would tell the user to log in when nothing asked.
    @Test func ordinaryPreControlNoiseIsNotAPrompt() {
        let connection = brokeredConnection()
        connection.ingest(Data("Last login: Tue Jul 21 09:14:02 2026 from 10.0.0.2\n".utf8))
        #expect(!connection.isAwaitingCredentials)
    }

    /// The region ends at control mode. Pane bytes can contain anything, including the word passcode,
    /// and a mirror that is already working must never be reclassified as needing a login.
    @Test func paneOutputAfterControlModeIsNotAPrompt() {
        let connection = brokeredConnection()
        connection.handle(.enter)
        connection.ingest(Data("%output %1 Password:\r\n".utf8))
        #expect(
            !connection.isAwaitingCredentials,
            "after control mode these are pane bytes, not the transport talking"
        )
    }

    /// What a caller actually sees. `stop()` and a stream `%exit` both discard the connection, so the
    /// reason has to be latched while it still exists — measured, an earlier version read through the
    /// live connection and found it nil every time.
    @Test func theVerdictSurvivesTheConnectionItCameFrom() {
        let view = RemoteTmuxViewConnection(
            host: RemoteTmuxHost(destination: "user@host", transport: .et, transportPort: 2039),
            ownerId: "test-owner"
        )
        let controller = RemoteTmuxController()
        let host = view.host
        view.onAwaitingCredentials = { controller.noteAwaitingCredentials(host: host) }
        #expect(!controller.hostAuth.isAwaiting(view.host))

        view.connection = brokeredConnection()
        view.connection?.ingest(Data("Passcode: ".utf8))
        #expect(view.connection?.isAwaitingCredentials == true)

        view.stop()
        #expect(view.connection == nil, "stop discards the connection, which is the whole problem")
        #expect(
            controller.hostAuth.isAwaiting(view.host),
            "the reason must outlive the connection, or the caller has nothing to report"
        )
    }

    /// A latched verdict must not be erased by a later teardown that has no connection to ask.
    @Test func aSecondTeardownDoesNotEraseTheVerdict() {
        let view = RemoteTmuxViewConnection(
            host: RemoteTmuxHost(destination: "user@host", transport: .et, transportPort: 2039),
            ownerId: "test-owner"
        )
        view.connection = brokeredConnection()
        view.connection?.ingest(Data("Passcode: ".utf8))
        let controller = RemoteTmuxController()
        let host = view.host
        view.onAwaitingCredentials = { controller.noteAwaitingCredentials(host: host) }
        view.stop()
        view.stop()
        #expect(controller.hostAuth.isAwaiting(view.host))
    }

    /// All three places that report "nothing mirrored" route through one function, so they cannot
    /// drift apart. Two of them used to compose the same generic sentence independently.
    @Test func oneClassifierDecidesWhatNothingMirroredMeans() {
        #expect(
            RemoteTmuxController.mirrorFailure(destination: "user@host", awaitingCredentials: true)
                == .authenticationRequired("user@host")
        )
        #expect(
            RemoteTmuxController.mirrorFailure(destination: "user@host", awaitingCredentials: false)
                == .unreachable("could not mirror any tmux session on user@host")
        )
    }

    /// The case the unit tests missed while the product was broken: by the time the attach gives up,
    /// the stream that saw the prompt has ended, and its teardown has already removed the view from the
    /// host map. Latching on the view was not enough — whoever asks has to find the verdict anyway.
    @Test func theVerdictOutlivesTheViewBeingDiscarded() {
        let host = RemoteTmuxHost(destination: "user@host", transport: .et, transportPort: 2039)
        let controller = RemoteTmuxController()
        controller.hostAuth.retire(host)

        let view = RemoteTmuxViewConnection(host: host, ownerId: "test-owner")
        var noted = false
        view.onAwaitingCredentials = { noted = true }
        view.connection = brokeredConnection()
        view.connection?.ingest(Data("Enter a passcode:\n".utf8))

        // The stream ends and everything holding the reason goes away.
        view.stop()
        #expect(noted, "the verdict has to be published before the view can be discarded")

        controller.hostAuth.note(host)
        #expect(
            RemoteTmuxController.mirrorFailure(
                destination: host.destination,
                awaitingCredentials: controller.hostAuth.isAwaiting(host)
            ) == .authenticationRequired(host.destination),
            "with no view and no connection left, the host-level note is the only thing that knows"
        )
        controller.hostAuth.retire(host)
    }

    /// A flushed line alone is enough. Measured in the product: a prompt arrives as a flushed preamble
    /// plus an unterminated tail, and either one has to classify on its own.
    @Test func aFlushedPreambleClassifiesWithoutTheTail() {
        let connection = brokeredConnection()
        connection.ingest(Data("Enter a passcode:\n".utf8))
        #expect(connection.isAwaitingCredentials)
    }

    /// The note has to be retired, or the fix becomes the bug it replaced.
    ///
    /// Storing the verdict per host is what lets it outlive the connection and the view that observed
    /// it. Left set, it also outlives the prompt: every later failure on that host — a plain network
    /// outage included — would report a login, which is the same misdiagnosis in mirror image and
    /// permanent. Reaching `.connected` is what proves the credentials were accepted.
    @Test func theHostNoteIsRetiredOnceTheHostConnects() {
        let host = RemoteTmuxHost(destination: "user@host", transport: .et, transportPort: 2039)
        let controller = RemoteTmuxController()
        controller.hostAuth.retire(host)

        controller.noteAwaitingCredentials(host: host)
        #expect(
            RemoteTmuxController.mirrorFailure(
                destination: host.destination,
                awaitingCredentials: controller.hostAuth.isAwaiting(host)
            ) == .authenticationRequired(host.destination)
        )

        controller.noteMirrorConnected(host: host)

        #expect(
            !controller.hostAuth.isAwaiting(host),
            "a host that connected is no longer waiting for a login"
        )
        #expect(
            RemoteTmuxController.mirrorFailure(
                destination: host.destination,
                awaitingCredentials: controller.hostAuth.isAwaiting(host)
            ) == .unreachable("could not mirror any tmux session on \(host.destination)"),
            "a later failure on a host that authenticated is not a login problem"
        )
    }

    @Test func aRetiredLoginDoesNotReclassifyALaterFailureThroughAHeldView() {
        let host = RemoteTmuxHost(destination: "user@host", transport: .et, transportPort: 2039)
        let controller = RemoteTmuxController()
        let view = RemoteTmuxViewConnection(host: host, ownerId: "test-owner")
        view.onAwaitingCredentials = { controller.noteAwaitingCredentials(host: host) }
        view.connection = brokeredConnection()
        view.connection?.ingest(Data("Passcode: ".utf8))
        view.stop()
        #expect(controller.multiplexedMirrorFailure(host: host, view: view)
            == .authenticationRequired(host.destination))

        // Attach holds its view across suspension, even if that view was removed
        // while a new connection authenticated. The old prompt is no longer a
        // valid diagnosis for this host's next failure.
        controller.noteMirrorConnected(host: host)
        if case .authenticationRequired = controller.multiplexedMirrorFailure(host: host, view: view) {
            Issue.record("a successful login must retire the verdict even when an attach still holds the old view")
        }
    }

    /// The message the user reads. "host unreachable" is the wrong classification for a host that
    /// answered and asked for credentials.
    @Test func theErrorNamesTheLoginRatherThanTheNetwork() {
        let message = RemoteTmuxError.authenticationRequired("user@host").message
        #expect(message.contains("user@host"), "the user has to know which host is asking")
        #expect(message.lowercased().contains("credentials"))
        #expect(
            !message.lowercased().contains("unreachable"),
            "the host answered; sending the user to the network is the bug being fixed"
        )
    }
}

/// A transport that plays one scripted attempt per spawn, in order, so a test can drive the
/// connection through a first attach and its reconnect attempts with real processes and pipes.
private struct ScriptedTransport: RemoteTmuxTransportProfile {
    enum Attempt: String {
        /// Enters control mode, then exits, so the connection reconnects.
        case attachThenExit
        /// Reports a busy master's refusal on stderr, prints a prompt and waits for an answer.
        case refusedAtPrompt
        /// Enters control mode and stays.
        case attach
    }

    let directory: URL
    let attempts: [Attempt]

    init(attempts: [Attempt]) throws {
        directory = URL(fileURLWithPath: "/tmp/cmux-xctest-iso", isDirectory: true)
            .appendingPathComponent("scripted-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.attempts = attempts
    }

    var attemptsStarted: Int {
        (try? String(contentsOf: directory.appendingPathComponent("count"), encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    func executablePath() -> String { "/bin/sh" }

    func controlStreamArgv(host: RemoteTmuxHost, sessionName: String, mode: RemoteTmuxControlAttachMode) -> [String] {
        let script = """
            n=$(cat "$1/count" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$1/count"
            shift
            eval "attempt=\\${$n:-attach}"
            case "$attempt" in
            attachThenExit) printf '\\033P1000p%%begin 1 1 0\\n%%end 1 1 0\\n'; exit 0 ;;
            refusedAtPrompt)
                echo 'mux_client_request_session: session request failed: Session open refused by peer' >&2
                printf 'Password: '
                exec cat > /dev/null ;;
            *) printf '\\033P1000p%%begin 1 1 0\\n%%end 1 1 0\\n'; exec cat > /dev/null ;;
            esac
            """
        return ["-c", script, "scripted-transport", directory.path] + attempts.map(\.rawValue)
    }

    func oneShotArgv(host: RemoteTmuxHost, remoteCommand: String) -> [String] { ["-c", "exit 1"] }

    var requiresPseudoTerminal: Bool { false }
    var remoteHalfSurvivesLocalExit: Bool { false }
}
