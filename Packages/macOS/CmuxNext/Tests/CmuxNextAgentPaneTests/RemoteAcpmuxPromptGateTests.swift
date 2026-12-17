import CmuxNextCompat
import CmuxNextDaemon
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A Cloud chat's credential restore runs beside its handshake without waking a paused machine,
/// so the chat draws at once; its prompts wait for it instead (`beforePrompt`, retrying with
/// reconnect if the open-time check could not reach the machine), so a turn never reaches a machine
/// that lost the chat's credential before the restore does ("Not logged in"). The attach does not
/// wait, and a restore that never ends holds a send no longer than the gate's limit.
@Suite(.timeLimit(.minutes(1))) struct RemoteAcpmuxPromptGateTests {
    typealias FakeClient = RemoteAcpmuxSteerTests.FakeClient
    typealias Frames = RemoteAcpmuxObserverTests.Frames

    private nonisolated final class CountingClient: AgentSessionRemoteClient {
        let isReadOnly = false
        let probes = Mutex<[String]>([])
        let hold: Task<Void, Never>?

        init(hold: Task<Void, Never>? = nil) { self.hold = hold }

        func attach(_ page: AgentSessionPage, events handler: @escaping @Sendable (AgentSessionRemoteEvent) -> Void) async throws -> Data {
            Data(#"{"session":{"sessionId":"sub"},"events":[],"hasMore":false,"lastSeq":1}"#.utf8)
        }
        func events(_ page: AgentSessionPage) async throws -> Data { Data(#"{"events":[],"hasMore":false,"lastSeq":1}"#.utf8) }
        func prompt(id: String, text: String) async throws -> Data { Data("{}".utf8) }
        func cancel() async throws {}
        func permission(id: String, option: String, answers: Data?, annotations: Data?, decisionNonce: String?,
                        personDecision: String?) async throws {}
        func detach() async {}
        func close() async {}
        func setModel(_ modelId: String) async throws -> Data { Data("{}".utf8) }
        func setMode(_ modeId: String) async throws -> Data { Data("{}".utf8) }
        func setConfig(id configId: String, value: String) async throws -> Data { Data("{}".utf8) }

        func servesLogin() async -> Bool { await record("login") }
        func servesSide() async -> Bool { await record("side") }
        func servesFork() async -> Bool { await record("fork") }

        private func record(_ name: String) async -> Bool {
            probes.withLock { $0.append(name) }
            if let hold { await hold.value }
            return true
        }
    }

    @Test func aPromptWaitsForTheRestoreAndTheAttachDoesNot() async throws {
        let release = AsyncStream<Void>.makeStream()
        let client = FakeClient(answer: #"{"prompt_id":"p1","turn_id":"t1","queued":false}"#)
        let frames = Frames()
        let wire = RemoteAcpmuxWire(client: client, session: "sub", beforePrompt: {
            for await _ in release.stream { break }
        })
        try await wire.open(onFrame: { frames.append($0) }, onClose: { _, _ in })
        wire.send(#"{"jsonrpc":"2.0","id":1,"method":"_acpmux/attach","params":{"sessionId":"sub"}}"#) { _ in }
        try await Self.waitUntil { frames.reply(1) != nil }

        wire.send(#"{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"sessionId":"sub","prompt":[{"type":"text","text":"hi"}],"_meta":{"acpmux":{"promptId":"p1"}}}}"#) { _ in }
        try await Task.sleep(for: .milliseconds(100))
        #expect(client.calls.withLock { $0 }.isEmpty, "the prompt went out before the restore ended")
        #expect(frames.reply(2) == nil)

        release.continuation.yield()
        try await Self.waitUntil { frames.reply(2) != nil }
        #expect(client.calls.withLock { $0 } == ["prompt p1 steer false"])
    }

    @Test func aRestoreThatNeverEndsHoldsASendOnlyUntilTheLimit() async {
        let clock = ContinuousClock()
        let began = clock.now
        // A shared `Task<Void, Never>.value` ignores caller cancellation; the gate must still return at `limit`.
        let hold = AsyncStream<Void>.makeStream()
        let stuck = Task<Void, Never> {
            for await _ in hold.stream { break }
        }
        await CloudCredentialPromptGate.bounded({ await stuck.value }, limit: .milliseconds(50))
        #expect(clock.now - began < .seconds(5))
        hold.continuation.finish()
        await stuck.value
    }

    @Test func aPausedOpenRetriesRestoreWithReconnectBeforeTheFirstPromptOnlyOnce() async {
        let calls = Mutex<[Bool]>([])
        let gate = CloudCredentialPromptGate { allowReconnect in
            calls.withLock { $0.append(allowReconnect) }
            return allowReconnect
        }
        await gate.waitBeforePrompt()
        await gate.waitBeforePrompt()
        #expect(calls.withLock { $0 } == [false, true])
    }

    @Test func knownCapabilitiesAnswerInitializeWithoutProbingTheClient() async throws {
        let client = CountingClient()
        let frames = Frames()
        let wire = RemoteAcpmuxWire(client: client, session: "sub", servesLogin: true, servesSide: true,
                                    servesFork: true, knownCapabilities: true)
        try await wire.open(onFrame: { frames.append($0) }, onClose: { _, _ in })
        wire.send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1}}"#) { _ in }
        try await Self.waitUntil { frames.reply(1) != nil }
        #expect(client.probes.withLock { $0 }.isEmpty)
        let acpmux = ((frames.reply(1)?["result"] as? [String: Any])?["_meta"] as? [String: Any])?["acpmux"] as? [String: Any]
        #expect((acpmux?["features"] as? [String])?.contains("agent_login") == true)
        #expect((acpmux?["features"] as? [String])?.contains("side_chat") == true)
        #expect((acpmux?["operations"] as? [String])?.contains(RemoteAcpmuxWire.forkMethod) == true)
    }

    @Test func unknownCapabilitiesProbeTheClientConcurrently() async throws {
        let release = AsyncStream<Void>.makeStream()
        let hold = Task<Void, Never> { for await _ in release.stream { break } }
        let client = CountingClient(hold: hold)
        let frames = Frames()
        let wire = RemoteAcpmuxWire(client: client, session: "sub")
        try await wire.open(onFrame: { frames.append($0) }, onClose: { _, _ in })
        wire.send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1}}"#) { _ in }
        // All three probes must begin while the first is still blocked (proving they do not serialize 3x reconnects).
        try await Self.waitUntil { client.probes.withLock { $0.count } == 3 }
        #expect(Set(client.probes.withLock { $0 }) == ["login", "side", "fork"])
        release.continuation.finish()
        await hold.value
        try await Self.waitUntil { frames.reply(1) != nil }
    }

    @Test func transientDaemonErrorsMapToReconnectingCodes() async throws {
        let client = AgentTabRemoteClient(client: AgentSessionAttachClient(surface: 1, endpoint: { throw DaemonError.notConnected }), mode: .attach)
        do {
            _ = try await client.mapped { throw DaemonError.notConnected }
            Issue.record("expected AgentSessionRemoteError")
        } catch let error as AgentSessionRemoteError {
            #expect(error.code == "native.not_connected")
        }
        do {
            _ = try await client.mapped { throw DaemonError.timedOut("attach") }
            Issue.record("expected AgentSessionRemoteError")
        } catch let error as AgentSessionRemoteError {
            #expect(error.code == "native.timed_out")
        }
    }

    private static func waitUntil(_ condition: @Sendable () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(condition())
    }
}
