import CmuxNextCollab
import CmuxNextWakeups
import Foundation
import Testing

/// Proves Section 9 primary project-first contract compliance (`contract.md` §9):
/// - `chief_context` decodes both `String` and `null` (and is never inferred from event bodies)
/// - Independent per-workspace ACLs: Bob sees only `remote_ws_01` and is denied `remote_ws_02` history, append, and WS
/// - Live revocation (`revoked` + `1008`) and epoch-3 regrant, unauthorized `user_c` denied, `local_ws_01` zero store calls
/// - Legacy v1 workspace-first adapter preserved when `/v1/collab/projects` returns 404
@Suite("CollabSection9ProjectTests")
struct CollabSection9ProjectTests {
    @Test("Section 9 wire codec decodes chief_context as String or null, thread subject, and enforces required role and member_epoch")
    func decodesSection9ChiefContextAndStrictRoles() throws {
        let codec = CollabWireCodec()
        let projectsJSON = Data("""
        {
          "projects": [
            {
              "project_id": "project_platform",
              "name": "platform",
              "chief_context": "chief_ctx_platform",
              "role": "owner",
              "member_epoch": 1,
              "created_at": "2026-12-18T21:00:00.000Z"
            },
            {
              "project_id": "project_plain",
              "name": "plain",
              "chief_context": null,
              "role": "viewer",
              "member_epoch": 2,
              "created_at": "2026-12-18T21:00:00.000Z"
            }
          ]
        }
        """.utf8)
        let projects = try codec.decodeProjectsList(projectsJSON)
        #expect(projects.count == 2)
        #expect(projects[0].chiefContext == "chief_ctx_platform")
        #expect(projects[0].role == .owner)
        #expect(projects[0].memberEpoch == 1)
        #expect(projects[1].chiefContext == nil)
        #expect(projects[1].role == .viewer)

        let channelsJSON = Data("""
        {
          "channels": [
            { "channel_id": "chan_platform", "project_id": "project_platform", "name": "platform", "chief_context": "chief_ctx_channel", "created_at": "2026-12-18T21:00:00.000Z" },
            { "channel_id": "chan_null", "project_id": "project_platform", "name": "general", "chief_context": null, "created_at": "2026-12-18T21:00:00.000Z" }
          ]
        }
        """.utf8)
        let channels = try codec.decodeProjectChannelsList(channelsJSON, projectID: "project_platform")
        #expect(channels[0].chiefContextLabel == "chief_ctx_channel")
        #expect(channels[0].resolvedChiefContext.contextID == "chief_ctx_channel")
        #expect(channels[1].chiefContextLabel == nil)
        #expect(channels[1].chiefContext == nil)

        let threadsJSON = Data("""
        { "threads": [{ "thread_id": "thr_worker_migration", "subject": "Worker migration", "created_at": "2026-12-18T21:00:00.000Z" }] }
        """.utf8)
        let threads = try codec.decodeProjectThreadsList(threadsJSON, channelID: "chan_platform")
        #expect(threads.count == 1)
        #expect(threads[0].title == "Worker migration")

        // Missing role or member_epoch must fail strictly
        let missingRole = Data(#"{"projects":[{"project_id":"p1","name":"n","chief_context":null,"member_epoch":1}]}"#.utf8)
        #expect(throws: CollabError.self) { _ = try codec.decodeProjectsList(missingRole) }
        let missingEpoch = Data(#"{"projects":[{"project_id":"p1","name":"n","chief_context":null,"role":"editor"}]}"#.utf8)
        #expect(throws: CollabError.self) { _ = try codec.decodeProjectsList(missingEpoch) }
    }

    @Test("Section 9 required two-workspace proof: Bob sees only remote_ws_01, is denied remote_ws_02, reconnects, revokes, and regrants at epoch 3")
    @MainActor
    func section9TwoWorkspaceAclAndLifecycleProof() async throws {
        let server = CollabProjectTestServer()
        let baseURL = URL(string: "https://collab.test.local")!

        func makeClient(token: String) -> CollabHTTPClient {
            CollabHTTPClient(
                baseURL: { baseURL },
                auth: { CollabAuthContext(bearerToken: token, teamID: "team_acme") },
                isEnabled: { true },
                transport: server.makeTransport()
            )
        }

        let clientA = makeClient(token: "tok_user_a")
        let clientB = makeClient(token: "tok_user_b")
        let clientC = makeClient(token: "tok_user_c")

        // 1. Alice creates project_platform, chan_platform (chief_context string), thr_worker_migration, links remote_ws_01 & remote_ws_02.
        let project = try await clientA.createProject(projectID: "project_platform", name: "platform", chiefContext: "chief_ctx_platform")
        #expect(project.chiefContext == "chief_ctx_platform")
        let channel = try await clientA.createProjectChannel(projectID: project.id, channelID: "chan_platform", name: "platform", chiefContext: "chief_ctx_channel")
        #expect(channel.chiefContextLabel == "chief_ctx_channel")
        let thread = try await clientA.createProjectThread(projectID: project.id, channelID: channel.id, threadID: "thr_worker_migration", subject: "Worker migration")
        #expect(thread.title == "Worker migration")

        _ = try await clientA.linkChannelWorkspace(projectID: project.id, channelID: channel.id, workspaceID: "remote_ws_01")
        _ = try await clientA.linkChannelWorkspace(projectID: project.id, channelID: channel.id, workspaceID: "remote_ws_02")

        // Share project_platform + remote_ws_01 with Bob as editor; keep remote_ws_02 private to Alice.
        let projMember = try await clientA.shareProjectMember(projectID: project.id, userID: "user_b", role: .editor, idempotencyKey: "proj-b-1")
        #expect(projMember.role == .editor && projMember.memberEpoch == 1)
        let wsShare = try await clientA.shareWorkspace(workspaceID: "remote_ws_01", userID: "user_b", role: .editor, idempotencyKey: "ws1-b-1")
        #expect(wsShare.role == .editor && wsShare.memberEpoch == 1)

        // 2. Alice sees both remote_ws_01 and remote_ws_02; Bob sees ONLY remote_ws_01.
        let aliceLinks = try await clientA.listChannelWorkspaces(projectID: project.id, channelID: channel.id)
        #expect(aliceLinks.map(\.workspaceID) == ["remote_ws_01", "remote_ws_02"])
        let bobLinks = try await clientB.listChannelWorkspaces(projectID: project.id, channelID: channel.id)
        #expect(bobLinks.map(\.workspaceID) == ["remote_ws_01"])

        // 3. Bob's history, append, and WebSocket against second linked workspace remote_ws_02 are ALL denied (404 collab.not_found).
        var bobWs02BackfillDenied = false
        do {
            _ = try await clientB.backfillProjectThreadEvents(projectID: project.id, channelID: channel.id, threadID: thread.id, workspaceID: "remote_ws_02")
        } catch let CollabError.server(status, code, _, _) {
            bobWs02BackfillDenied = (status == 404 && code == .notFound)
        }
        #expect(bobWs02BackfillDenied)

        var bobWs02AppendDenied = false
        do {
            _ = try await clientB.appendProjectThreadEvent(projectID: project.id, channelID: channel.id, threadID: thread.id, workspaceID: "remote_ws_02", idempotencyKey: "bad-ws2", body: .message(text: "probe"))
        } catch let CollabError.server(status, code, _, _) {
            bobWs02AppendDenied = (status == 404 && code == .notFound)
        }
        #expect(bobWs02AppendDenied)

        var bobWs02SocketDenied = false
        do {
            _ = try await server.makeConnector(token: "tok_user_b").connect(
                target: .projectThread(projectID: project.id, channelID: channel.id, threadID: thread.id, workspaceID: "remote_ws_02"),
                afterSeq: 0
            )
        } catch let CollabError.server(status, code, _, _) {
            bobWs02SocketDenied = (status == 404 && code == .notFound)
        }
        #expect(bobWs02SocketDenied)

        // 4. Refresh Bob's CollabStore via Section 9 primary flow: populates project channel, thread, chief_context, and ONLY remote_ws_01.
        let bobSocket = CollabRoomSocket(connector: server.makeConnector(token: "tok_user_b"), backoff: Backoff(initial: .milliseconds(5), maximum: .milliseconds(20)))
        let bobStore = CollabStore(client: clientB, socket: bobSocket, isEnabled: true)
        await bobStore.refresh()
        #expect(bobStore.state.projects.map(\.id) == ["project_platform"])
        #expect(bobStore.state.sharedWorkspaces.map(\.id) == ["remote_ws_01"])
        #expect(bobStore.state.selectedChannel?.chiefContextLabel == "chief_ctx_channel")
        #expect(bobStore.state.selectedChannel?.linkedWorkspaceIDs == ["remote_ws_01"])
        #expect(bobStore.state.selectedThreadID == "thr_worker_migration")

        // 5. Exchange durable message + collaboration events via Section 9 per-workspace path + idempotency retry & conflict.
        let ev1 = try await clientA.appendProjectThreadEvent(projectID: project.id, channelID: channel.id, threadID: thread.id, workspaceID: "remote_ws_01", idempotencyKey: "p-msg-1", body: .message(text: "hello from A"))
        #expect(ev1.seq == 1 && ev1.projectID == project.id && ev1.threadID == thread.id && ev1.workspaceID == "remote_ws_01")
        let retry1 = try await clientA.appendProjectThreadEvent(projectID: project.id, channelID: channel.id, threadID: thread.id, workspaceID: "remote_ws_01", idempotencyKey: "p-msg-1", body: .message(text: "hello from A"))
        #expect(retry1.seq == 1 && retry1.id == ev1.id)
        var conflictHit = false
        do {
            _ = try await clientA.appendProjectThreadEvent(projectID: project.id, channelID: channel.id, threadID: thread.id, workspaceID: "remote_ws_01", idempotencyKey: "p-msg-1", body: .message(text: "changed body"))
        } catch let CollabError.server(status, code, _, _) {
            conflictHit = (status == 409 && code == .idempotencyConflict)
        }
        #expect(conflictHit)

        let ev2 = try await bobStore.appendProjectThreadEvent(projectID: project.id, channelID: channel.id, threadID: thread.id, workspaceID: "remote_ws_01", body: .collaboration(.init(resourceID: "doc_01", operation: "selection", selection: .init(start: 1, end: 5))), idempotencyKey: "p-collab-b")
        #expect(ev2.seq == 2)

        // Backfill after=1 returns only seq 2.
        let page = try await clientB.backfillProjectThreadEvents(projectID: project.id, channelID: channel.id, threadID: thread.id, workspaceID: "remote_ws_01", after: 1)
        #expect(page.events.map(\.seq) == [2])

        // 6. Live revocation + epoch-3 regrant.
        let revoked = try await clientA.revokeShare(workspaceID: "remote_ws_01", userID: "user_b")
        #expect(revoked.revoked && revoked.memberEpoch == 2)
        try await Task.sleep(for: .milliseconds(40))
        if case .revoked = bobStore.state.connectionState {
            // Expected live revocation over Section 9 room socket.
        } else {
            Issue.record("Expected Bob's Section 9 room socket to transition to .revoked, got \(bobStore.state.connectionState)")
        }
        let regranted = try await clientA.shareWorkspace(workspaceID: "remote_ws_01", userID: "user_b", role: .editor, idempotencyKey: "ws1-b-regrant")
        #expect(regranted.memberEpoch == 3 && regranted.role == .editor)
        bobStore.stopRoomSocket()

        // 7. Unauthorized user_c sees zero projects and is denied channels.
        let cProjects = try await clientC.listProjects()
        #expect(cProjects.isEmpty)
        var cDenied = false
        do { _ = try await clientC.listProjectChannels(projectID: project.id) } catch let CollabError.server(status, code, _, _) {
            cDenied = (status == 404 && code == .notFound)
        }
        #expect(cDenied)

        // 8. Local workspace link/backfill fails client-side with ZERO server store calls.
        let callsBeforeLocal = await server.storeCallCount
        var localRefused = false
        do {
            _ = try await clientA.linkChannelWorkspace(projectID: project.id, channelID: channel.id, workspaceID: "local_ws_01")
        } catch CollabError.localWorkspacePrivate {
            localRefused = true
        }
        #expect(localRefused)
        let callsAfterLocal = await server.storeCallCount
        #expect(callsAfterLocal == callsBeforeLocal)
    }

    @Test("Legacy v1 adapter fallback continues working when /v1/collab/projects returns 404")
    @MainActor
    func legacyV1CompatibilityFallback() async throws {
        let legacyServer = CollabContractTestServer()
        let baseURL = URL(string: "https://legacy.collab.local")!
        let clientA = CollabHTTPClient(
            baseURL: { baseURL },
            auth: { CollabAuthContext(bearerToken: "tok_user_a", teamID: "team_acme") },
            isEnabled: { true },
            transport: legacyServer.makeTransport()
        )
        _ = try await clientA.shareWorkspace(workspaceID: "remote_ws_01", userID: "user_b", role: .editor, idempotencyKey: "leg-share-1")
        _ = try await clientA.createChannel(workspaceID: "remote_ws_01", name: "general")

        let socket = CollabRoomSocket(connector: legacyServer.makeConnector(token: "tok_user_a"))
        let store = CollabStore(client: clientA, socket: socket, isEnabled: true)
        await store.refresh()
        #expect(store.state.projects.isEmpty)
        #expect(store.state.sharedWorkspaces.map(\.id) == ["remote_ws_01"])
        #expect(store.state.selectedChannel?.name == "general")
        store.stopRoomSocket()
    }
}
