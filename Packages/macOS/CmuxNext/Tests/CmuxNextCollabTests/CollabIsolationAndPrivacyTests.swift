import CmuxNextCollab
import Foundation
import Testing

@MainActor
struct CollabIsolationAndPrivacyTests {
    @Test func disabledByDefaultMakesZeroNetworkTraffic() async throws {
        let httpCounter = CallCounter()
        let wsCounter = CallCounter()
        let transport = CountingHTTPTransport(counter: httpCounter)
        let connector = CountingSocketConnector(counter: wsCounter)
        let client = CollabHTTPClient(
            baseURL: { URL(string: "http://127.0.0.1:8787") },
            auth: { CollabAuthContext(bearerToken: "tok_a", teamID: "team_1") },
            isEnabled: { false },
            transport: transport
        )
        let store = CollabStore(client: client, socket: CollabRoomSocket(connector: connector), isEnabled: false)

        #expect(store.state.isEnabled == false)
        #expect(store.state.connectionState == .disabled)

        await store.refresh()
        await store.loadChannels(workspaceID: "remote_ws_01", autoConnect: true)
        await store.openChannel(workspaceID: "remote_ws_01", channelID: "chan_general")
        await store.backfillChannel(workspaceID: "remote_ws_01", channelID: "chan_general")
        await store.updatePresence(.online)

        await #expect(throws: CollabError.featureDisabled) {
            _ = try await store.sendMessage("should never send")
        }
        await #expect(throws: CollabError.featureDisabled) {
            _ = try await store.createChannel(name: "general", workspaceID: "remote_ws_01")
        }
        await #expect(throws: CollabError.featureDisabled) {
            _ = try await store.shareRemoteWorkspace(workspaceID: "remote_ws_01", userID: "user_b", role: .editor)
        }
        await #expect(throws: CollabError.featureDisabled) {
            try await store.revokeWorkspaceShare(workspaceID: "remote_ws_01", userID: "user_b")
        }

        #expect(await httpCounter.value == 0)
        #expect(await wsCounter.value == 0)
    }

    @Test func localWorkspacesAreStrictlyPrivateAndNeverShareable() async throws {
        let guardPolicy = CollabPrivacyGuard()
        let candidates = [
            CollabWorkspaceCandidate(id: "ws_local_1", machineID: "local", locality: .local, title: "Private Mac Work"),
            CollabWorkspaceCandidate(id: "local_ws_like_remote", machineID: "ssh-dev", locality: .remote, title: "Spoofed Prefix"),
            CollabWorkspaceCandidate(id: "remote_ws_01", machineID: "ssh-dev", locality: .remote, title: "Staging Box", remoteHostLabel: "staging"),
        ]

        let shareable = guardPolicy.shareableRemoteWorkspaces(from: candidates)
        #expect(shareable.map { $0.id } == ["remote_ws_01"])

        #expect(throws: CollabError.localWorkspacePrivate) {
            try guardPolicy.validateShareableWorkspace(candidates[0])
        }
        #expect(throws: CollabError.localWorkspacePrivate) {
            try guardPolicy.validateRemoteWorkspaceID("ws_local_1", localWorkspaceIDs: ["ws_local_1"])
        }
        #expect(throws: CollabError.localWorkspacePrivate) {
            try guardPolicy.validateRemoteWorkspaceID("local_ws_01", localWorkspaceIDs: [])
        }

        // Also prove CollabHTTPClient refuses before touching transport.
        let httpCounter = CallCounter()
        let client = CollabHTTPClient(
            baseURL: { URL(string: "http://127.0.0.1:8787") },
            auth: { CollabAuthContext(bearerToken: "tok_a", teamID: "team_1") },
            isEnabled: { true },
            transport: CountingHTTPTransport(counter: httpCounter)
        )
        await #expect(throws: CollabError.localWorkspacePrivate) {
            _ = try await client.shareWorkspace(
                workspaceID: "ws_local_1",
                localWorkspaceIDs: ["ws_local_1"],
                userID: "user_b",
                role: .editor,
                idempotencyKey: "k1"
            )
        }
        #expect(await httpCounter.value == 0)
    }

    @Test func privacyGuardRejectsTerminalPathsSecretsAndOversizedPayloads() throws {
        let guardPolicy = CollabPrivacyGuard()

        // Valid payloads pass.
        try guardPolicy.validateEventBody(.message(text: "Deployed staging revision 42."))
        try guardPolicy.validateEventBody(.collaboration(CollabCollaborationBody(
            resourceID: "doc_01",
            operation: "selection",
            selection: .init(start: 4, end: 9)
        )))
        let validatedName = try guardPolicy.validateChannelName("#engineering")
        #expect(validatedName == "engineering")

        // Paths rejected (never silently forwarded).
        #expect(throws: CollabError.self) {
            try guardPolicy.validateEventBody(.message(text: "Open /Users/alice/.ssh/id_rsa please"))
        }
        #expect(throws: CollabError.self) {
            try guardPolicy.validateEventBody(.message(text: "Check ~/.aws/credentials"))
        }
        #expect(throws: CollabError.self) {
            try guardPolicy.validateEventBody(.message(text: "See file:///private/var/secret"))
        }

        // Secrets & tokens rejected.
        #expect(throws: CollabError.self) {
            try guardPolicy.validateEventBody(.message(text: "Authorization: Bearer super_secret_token_1234567890"))
        }
        #expect(throws: CollabError.self) {
            try guardPolicy.validateEventBody(.message(text: "Key is sk-live1234567890abcdefghij"))
        }
        #expect(throws: CollabError.self) {
            try guardPolicy.validateEventBody(.message(text: "api_key=my_secret_value_99"))
        }

        // Forbidden terminal/input/env keys rejected.
        #expect(throws: CollabError.self) {
            try guardPolicy.validateJSONKeys(["resource_id", "terminal_input"])
        }
        #expect(throws: CollabError.self) {
            try guardPolicy.validateEventBody(.collaboration(CollabCollaborationBody(resourceID: "pty", operation: "stdin")))
        }

        // > 32 KiB rejected.
        let oversized = String(repeating: "a", count: 33 * 1024)
        #expect(throws: CollabError.self) {
            try guardPolicy.validateEventBody(.message(text: oversized))
        }

        // Invalid channel names rejected.
        #expect(throws: CollabError.self) { _ = try guardPolicy.validateChannelName("") }
        #expect(throws: CollabError.self) { _ = try guardPolicy.validateChannelName(String(repeating: "x", count: 81)) }
        #expect(throws: CollabError.self) { _ = try guardPolicy.validateChannelName("bad\nchannel") }
    }
}

private actor CallCounter {
    var value = 0
    func increment() { value += 1 }
}

private nonisolated struct CountingHTTPTransport: CollabHTTPTransport {
    let counter: CallCounter
    func send(_ request: URLRequest) async throws -> (status: Int, data: Data) {
        await counter.increment()
        return (500, Data())
    }
}

private nonisolated struct CountingSocketConnector: CollabSocketConnector {
    let counter: CallCounter
    func connect(workspaceID: String, channelID: String, afterSeq: Int64) async throws -> any CollabSocketConnection {
        await counter.increment()
        throw CollabError.transport("unexpected socket connect")
    }
}
