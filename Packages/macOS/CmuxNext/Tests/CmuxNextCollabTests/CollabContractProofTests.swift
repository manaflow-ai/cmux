import CmuxNextCollab
import CmuxNextWakeups
import Foundation
import Testing

/// Proves all 7 end-to-end collaboration scenarios defined in `contract.md` §6 using real `CollabStore`,
/// `CollabHTTPClient`, and `CollabRoomSocket` instances for principals `user_a`, `user_b`, and unauthorized `user_c`.
@MainActor
struct CollabContractProofTests {
    @Test func serverDisabledReturns404BeforeAuthAndPerformsNoStoreWork() async throws {
        let server = CollabContractTestServer()
        await server.setCollabEnabled(false)
        let clientA = makeClient(server: server, token: "tok_user_a")

        do {
            _ = try await clientA.listWorkspaces()
            Issue.record("Expected 404 when COLLAB_ENABLED=false")
        } catch let CollabError.server(status, _, _, _) {
            #expect(status == 404)
        }
        #expect(await server.storeTouchCount == 0)
    }

    @Test func twoUsersCollaborateReconnectRevokeUnauthorizedDeniedAndLocalPrivate() async throws {
        let server = CollabContractTestServer()
        let (storeA, clientA) = makeParticipant(server: server, token: "tok_user_a", userID: "user_a", name: "Alice")
        let (storeB, clientB) = makeParticipant(server: server, token: "tok_user_b", userID: "user_b", name: "Bob")
        let (storeC, clientC) = makeParticipant(server: server, token: "tok_user_c", userID: "user_c", name: "Charlie")
        defer {
            storeA.stopRoomSocket()
            storeB.stopRoomSocket()
            storeC.stopRoomSocket()
        }

        // 1. A refreshes workspaces, creates chan_general, and explicitly shares remote_ws_01 with B as editor.
        await storeA.refresh()
        #expect(storeA.state.sharedWorkspaces.map { $0.id } == ["remote_ws_01"])
        let channel = try await storeA.createChannel(name: "general", workspaceID: "remote_ws_01")
        #expect(channel.id == "chan_general")

        let share1 = try await storeA.shareRemoteWorkspace(workspaceID: "remote_ws_01", userID: "user_b", role: .editor, idempotencyKey: "share-a-001")
        #expect(share1.role == .editor)
        #expect(share1.isActive)

        // Idempotent share repeat returns same row; changed role with same key triggers 409 collab.idempotency_conflict.
        let shareRepeat = try await storeA.shareRemoteWorkspace(workspaceID: "remote_ws_01", userID: "user_b", role: .editor, idempotencyKey: "share-a-001")
        #expect(shareRepeat == share1)
        do {
            _ = try await storeA.shareRemoteWorkspace(workspaceID: "remote_ws_01", userID: "user_b", role: .viewer, idempotencyKey: "share-a-001")
            Issue.record("Expected 409 idempotency conflict")
        } catch let error as CollabError {
            #expect(error.isIdempotencyConflict)
        }

        // 2. A and B connect to chan_general, exchange messages, and append a collaboration selection event.
        await storeB.refresh()
        #expect(storeB.state.sharedWorkspaces.map { $0.id } == ["remote_ws_01"])
        #expect(storeB.state.selectedChannelID == "chan_general")

        await waitUntil {
            if case .connected = storeA.state.connectionState, case .connected = storeB.state.connectionState {
                return true
            }
            return false
        }

        _ = try await storeA.sendMessage("hello from A", idempotencyKey: "msg-a-01")
        _ = try await storeB.sendMessage("hello back from B", idempotencyKey: "msg-b-01")
        _ = try await storeB.sendCollaborationUpdate(
            CollabCollaborationBody(resourceID: "doc_01", operation: "selection", selection: .init(start: 4, end: 9)),
            idempotencyKey: "collab-b-01"
        )

        await waitUntil {
            storeA.state.activeEvents.count == 3 && storeB.state.activeEvents.count == 3
        }
        #expect(storeA.state.activeEvents.map { $0.seq } == [1, 2, 3])
        #expect(storeB.state.activeEvents.map { $0.seq } == [1, 2, 3])
        #expect(storeA.state.activeEvents[2].collaborationUpdate == CollabCollaborationBody(resourceID: "doc_01", operation: "selection", selection: .init(start: 4, end: 9)))
        #expect(storeA.state.activePresence.contains(where: { $0.id == "user_b" && $0.state == .online }))

        // 3. B disconnects, A appends seq #4, B reconnects with after=3 -> B receives exactly seq #4 with no duplicates.
        storeB.stopRoomSocket()
        let ev4 = try await clientA.appendEvent(
            workspaceID: "remote_ws_01",
            channelID: "chan_general",
            idempotencyKey: "msg-a-02",
            body: .message(text: "missed while B offline")
        )
        #expect(ev4.seq == 4)

        await storeB.openChannel(workspaceID: "remote_ws_01", channelID: "chan_general")
        await waitUntil {
            if case .connected = storeB.state.connectionState {
                return storeB.state.activeEvents.map { $0.seq } == [1, 2, 3, 4]
            }
            return false
        }
        #expect(storeB.state.activeEvents.count == 4)
        #expect(storeB.state.activeEvents.last?.messageText == "missed while B offline")

        // 4. A revokes B -> B's open socket receives revoked + closes (1008); B's HTTP backfill, append & reconnect denied.
        try await storeA.revokeWorkspaceShare(workspaceID: "remote_ws_01", userID: "user_b")
        await waitUntil {
            if case .revoked = storeB.state.connectionState { return true }
            return false
        }
        #expect(storeB.state.selectedWorkspace?.isRevoked == true)
        #expect(storeB.state.activePresence.isEmpty)

        do {
            _ = try await clientB.backfillEvents(workspaceID: "remote_ws_01", channelID: "chan_general", after: 0)
            Issue.record("Revoked B backfill must be denied")
        } catch let error as CollabError {
            #expect(error.isAccessDenied)
        }
        do {
            _ = try await clientB.appendEvent(workspaceID: "remote_ws_01", channelID: "chan_general", idempotencyKey: "msg-b-after-revoke", body: .message(text: "denied"))
            Issue.record("Revoked B append must be denied")
        } catch let error as CollabError {
            #expect(error.isAccessDenied)
        }
        do {
            _ = try await server.makeConnector(token: "tok_user_b").connect(workspaceID: "remote_ws_01", channelID: "chan_general", afterSeq: 4)
            Issue.record("Revoked B WS reconnect must be denied")
        } catch let error as CollabError {
            #expect(error.isAccessDenied)
        }

        // 5. Unauthorized third user C is denied workspace listing, channel listing, backfill, append, and WS upgrade.
        let cWorkspaces = try await clientC.listWorkspaces()
        #expect(cWorkspaces.isEmpty)
        do {
            _ = try await clientC.listChannels(workspaceID: "remote_ws_01")
            Issue.record("C listChannels must be denied")
        } catch let error as CollabError {
            #expect(error.isAccessDenied)
        }
        do {
            _ = try await clientC.backfillEvents(workspaceID: "remote_ws_01", channelID: "chan_general", after: 0)
            Issue.record("C backfill must be denied")
        } catch let error as CollabError {
            #expect(error.isAccessDenied)
        }
        do {
            _ = try await clientC.appendEvent(workspaceID: "remote_ws_01", channelID: "chan_general", idempotencyKey: "msg-c-01", body: .message(text: "denied"))
            Issue.record("C append must be denied")
        } catch let error as CollabError {
            #expect(error.isAccessDenied)
        }
        do {
            _ = try await server.makeConnector(token: "tok_user_c").connect(workspaceID: "remote_ws_01", channelID: "chan_general", afterSeq: 0)
            Issue.record("C WS upgrade must be denied")
        } catch let error as CollabError {
            #expect(error.isAccessDenied)
        }

        // 6. Local private workspace with similar ID is never listed and never shareable.
        await #expect(throws: CollabError.localWorkspacePrivate) {
            _ = try await clientA.shareWorkspace(workspaceID: "local_ws_01", userID: "user_b", role: .editor, idempotencyKey: "share-local")
        }

        // 7. Replaying an append's idempotency key returns the same seq; changed body returns 409 conflict.
        let replay = try await clientA.appendEvent(
            workspaceID: "remote_ws_01",
            channelID: "chan_general",
            idempotencyKey: "msg-a-02",
            body: .message(text: "missed while B offline")
        )
        #expect(replay.seq == ev4.seq)
        #expect(replay.id == ev4.id)
        do {
            _ = try await clientA.appendEvent(
                workspaceID: "remote_ws_01",
                channelID: "chan_general",
                idempotencyKey: "msg-a-02",
                body: .message(text: "mutated payload")
            )
            Issue.record("Expected 409 collab.idempotency_conflict on mutated payload")
        } catch let error as CollabError {
            #expect(error.isIdempotencyConflict)
        }

        // 8. Regrant B as viewer (strictly higher member_epoch): B regains read access, cannot append, then regrant editor restores append.
        let regrantViewer = try await storeA.shareRemoteWorkspace(
            workspaceID: "remote_ws_01",
            userID: "user_b",
            role: .viewer,
            idempotencyKey: "regrant-b-viewer-001"
        )
        #expect(regrantViewer.role == .viewer)
        #expect(regrantViewer.memberEpoch > 2)
        await storeB.refresh()
        #expect(storeB.state.sharedWorkspaces.first?.role == .viewer)
        #expect(storeB.state.sharedWorkspaces.first?.memberEpoch == regrantViewer.memberEpoch)
        #expect(storeB.state.sharedWorkspaces.first?.isRevoked == false)
        do {
            _ = try await clientB.appendEvent(
                workspaceID: "remote_ws_01",
                channelID: "chan_general",
                idempotencyKey: "msg-b-viewer-denied",
                body: .message(text: "viewer cannot post")
            )
            Issue.record("Viewer append must be denied with 403")
        } catch let error as CollabError {
            #expect(error.isAccessDenied)
        }

        let regrantEditor = try await storeA.shareRemoteWorkspace(
            workspaceID: "remote_ws_01",
            userID: "user_b",
            role: .editor,
            idempotencyKey: "regrant-b-editor-001"
        )
        #expect(regrantEditor.role == .editor)
        #expect(regrantEditor.memberEpoch > regrantViewer.memberEpoch)
        await storeB.refresh()
        #expect(storeB.state.sharedWorkspaces.first?.role == .editor)
        let postRegrant = try await clientB.appendEvent(
            workspaceID: "remote_ws_01",
            channelID: "chan_general",
            idempotencyKey: "msg-b-regranted-001",
            body: .message(text: "back as editor after regrant")
        )
        #expect(postRegrant.seq == 5)
    }

    @Test func firstRemoteShareFromEmptyStateAndFlatChannelListAcrossWorkspaces() async throws {
        let server = CollabContractTestServer(startEmpty: true)
        let (storeA, _) = makeParticipant(server: server, token: "tok_user_a", userID: "user_a", name: "Alice")
        let (storeB, _) = makeParticipant(server: server, token: "tok_user_b", userID: "user_b", name: "Bob")
        defer {
            storeA.stopRoomSocket()
            storeB.stopRoomSocket()
        }

        // Empty state initially: zero shared workspaces for both A and B.
        await storeA.refresh()
        await storeB.refresh()
        #expect(storeA.state.sharedWorkspaces.isEmpty)
        #expect(storeB.state.sharedWorkspaces.isEmpty)

        // Malformed / self-share / owner-role requests MUST fail and MUST NOT lazily provision a collab row.
        do {
            _ = try await storeA.shareRemoteWorkspace(workspaceID: "remote_ws_01", userID: "user_a", role: .editor, idempotencyKey: "self-share-bad")
            Issue.record("Self-share must be rejected")
        } catch is CollabError {}
        do {
            _ = try await storeA.shareRemoteWorkspace(workspaceID: "remote_ws_01", userID: "user_b", role: .owner, idempotencyKey: "owner-role-bad")
            Issue.record("Assigning owner role via POST /shares must be rejected")
        } catch is CollabError {}
        await storeA.refresh()
        #expect(storeA.state.sharedWorkspaces.isEmpty)

        // First explicit remote share from empty state promotes remote_ws_01 and populates both clients.
        let firstShare = try await storeA.shareRemoteWorkspace(
            workspaceID: "remote_ws_01",
            userID: "user_b",
            role: .editor,
            idempotencyKey: "first-share-001"
        )
        #expect(firstShare.memberEpoch == 1)
        #expect(storeA.state.sharedWorkspaces.map { $0.id } == ["remote_ws_01"])
        #expect(storeA.state.sharedWorkspaces.first?.role == .owner)

        _ = try await storeA.createChannel(name: "general", workspaceID: "remote_ws_01")
        _ = try await storeA.createChannel(name: "deploys", workspaceID: "remote_ws_01")
        await storeB.refresh()
        #expect(storeB.state.sharedWorkspaces.first?.role == .editor)
        #expect(storeB.state.flatTeamChannels.map { $0.channel.name } == ["general", "deploys"])

        // Durable POST /events rejects ephemeral presence kind (`contract.md` §3).
        do {
            _ = try await storeA.appendEvent(body: .presence(state: .online), idempotencyKey: "bad-presence-http")
            Issue.record("Presence must not be accepted on durable POST /events")
        } catch let CollabError.rejectedPayload(reason) {
            #expect(reason.contains("ephemeral"))
        }
    }

    private func makeClient(server: CollabContractTestServer, token: String) -> CollabHTTPClient {
        CollabHTTPClient(
            baseURL: { URL(string: "http://127.0.0.1:8787") },
            auth: { CollabAuthContext(bearerToken: token, teamID: "tenant_1") },
            isEnabled: { true },
            transport: server.makeTransport()
        )
    }

    private func makeParticipant(
        server: CollabContractTestServer,
        token: String,
        userID: String,
        name: String
    ) -> (CollabStore, CollabHTTPClient) {
        let client = makeClient(server: server, token: token)
        let socket = CollabRoomSocket(
            connector: server.makeConnector(token: token),
            backoff: Backoff(initial: .milliseconds(10), maximum: .milliseconds(50))
        )
        let store = CollabStore(client: client, socket: socket, isEnabled: true)
        var initial = store.state
        initial.currentUserID = userID
        initial.currentUserDisplayName = name
        store.applyPreviewState(initial)
        return (store, client)
    }

    private func waitUntil(timeoutMs: Int = 2000, condition: @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        while !condition(), ContinuousClock.now < deadline {
            // poll-allow: test wait helper waiting for async actor/WS delivery within a 2 s cap.
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}
