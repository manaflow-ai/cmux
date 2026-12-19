import AppKit
import CmuxNextCollab
import Foundation
import Testing

@MainActor
struct CollabReducerAndCodecTests {
    @Test func wireCodecRoundTripsContractPayloadsAndIgnoresUnknownFrames() throws {
        let codec = CollabWireCodec()

        let wsJSON = Data(#"{"workspaces":[{"workspace_id":"remote_ws_01","remote_workspace_id":"remote_ws_01","display_name":"Staging","role":"owner","member_epoch":3,"created_at":"2026-12-18T20:00:00.000Z"}]}"#.utf8)
        let workspaces = try codec.decodeWorkspacesList(wsJSON)
        #expect(workspaces.count == 1)
        #expect(workspaces[0].id == "remote_ws_01")
        #expect(workspaces[0].role == .owner)
        #expect(workspaces[0].memberEpoch == 3)

        let helloFrame = try codec.decodeServerFrame(#"{"v":1,"t":"hello","workspace_id":"remote_ws_01","channel_id":"chan_general","member_epoch":1,"next_seq":8}"#)
        #expect(helloFrame == .hello(workspaceID: "remote_ws_01", channelID: "chan_general", memberEpoch: 1, nextSeq: 8))

        let eventFrame = try codec.decodeServerFrame(#"{"v":1,"t":"event","seq":8,"event_id":"evt_02","idempotency_key":"msg-b-01","kind":"message","actor_id":"user_b","body":{"text":"hello back"},"created_at":"2026-12-18T20:03:00.000Z"}"#)
        if case let .event(ev) = eventFrame {
            #expect(ev.seq == 8)
            #expect(ev.id == "evt_02")
            #expect(ev.actorID == "user_b")
            #expect(ev.messageText == "hello back")
        } else {
            Issue.record("Expected event frame")
        }

        let ackFrame = try codec.decodeServerFrame(#"{"v":1,"t":"ack","idempotency_key":"msg-b-01","seq":8,"event_id":"evt_02"}"#)
        #expect(ackFrame == .ack(idempotencyKey: "msg-b-01", seq: 8, eventID: "evt_02"))

        let presenceFrame = try codec.decodeServerFrame(#"{"v":1,"t":"presence","user_id":"user_b","state":"online"}"#)
        #expect(presenceFrame == .presence(userID: "user_b", state: .online))

        let revokedFrame = try codec.decodeServerFrame(#"{"v":1,"t":"revoked","reason":"membership_revoked","member_epoch":2}"#)
        #expect(revokedFrame == .revoked(reason: "membership_revoked", memberEpoch: 2))

        // Unknown frame types must be ignored per contract.md §4.
        let unknownFrame = try codec.decodeServerFrame(#"{"v":1,"t":"future_experimental_signal","foo":"bar"}"#)
        #expect(unknownFrame == .ignored(type: "future_experimental_signal"))

        // Stable refusal code parsing per contract.md §2.
        let err409 = codec.decodeServerError(status: 409, data: Data(#"{"code":"collab.idempotency_conflict","message":"Body mismatch"}"#.utf8))
        #expect(err409.isIdempotencyConflict)
        let err403Local = codec.decodeServerError(status: 403, data: Data(#"{"code":"collab.local_private","message":"Local private"}"#.utf8))
        #expect(err403Local == .localWorkspacePrivate)
    }

    @Test func reducerHandlesUnreadDeduplicationOptimisticReconcileAndTeamSwitch() {
        let reducer = CollabStateReducer()
        var state = CollabState(isEnabled: true)
        state.currentUserID = "user_a"
        state.teams = [
            CollabTeam(id: "team_1", name: "Core"),
            CollabTeam(id: "team_2", name: "Infra"),
        ]
        state.selectedTeamID = "team_1"

        reducer.applyWorkspaces([
            CollabSharedWorkspace(id: "remote_ws_01", remoteWorkspaceID: "remote_ws_01", displayName: "Staging", role: .owner),
        ], state: &state)
        reducer.applyChannels([
            CollabChannel(id: "chan_general", workspaceID: "remote_ws_01", name: "general"),
            CollabChannel(id: "chan_alerts", workspaceID: "remote_ws_01", name: "alerts"),
        ], workspaceID: "remote_ws_01", state: &state)
        reducer.selectChannel(workspaceID: "remote_ws_01", channelID: "chan_general", state: &state)

        // Incoming message on background channel increments unread.
        let alertsKey = CollabChannelKey(workspaceID: "remote_ws_01", channelID: "chan_alerts")
        let bgMsg = CollabChannelEvent(id: "e1", seq: 1, idempotencyKey: "k1", kind: .message, actorID: "user_b", body: .message(text: "Deploy complete"))
        reducer.mergeEvents([bgMsg], key: alertsKey, state: &state)
        #expect(state.channelsByWorkspace["remote_ws_01"]?.first(where: { $0.id == "chan_alerts" })?.unreadCount == 1)
        #expect(state.totalUnreadCount == 1)

        // Selecting alerts clears unread.
        reducer.selectChannel(workspaceID: "remote_ws_01", channelID: "chan_alerts", state: &state)
        #expect(state.totalUnreadCount == 0)

        // Optimistic send + server ack + duplicate event produces exactly 1 canonical row.
        let opt = CollabChannelEvent(id: "pending-k2", seq: 0, idempotencyKey: "k2", kind: .message, actorID: "user_a", body: .message(text: "Acked msg"), deliveryState: .sending)
        reducer.insertOptimisticEvent(opt, key: alertsKey, state: &state)
        reducer.applyAck(idempotencyKey: "k2", seq: 2, eventID: "e2", key: alertsKey, state: &state)
        let serverEcho = CollabChannelEvent(id: "e2", seq: 2, idempotencyKey: "k2", kind: .message, actorID: "user_a", body: .message(text: "Acked msg"), deliveryState: .sent)
        reducer.mergeEvents([serverEcho, bgMsg], key: alertsKey, state: &state)
        #expect(state.eventsByChannel[alertsKey]?.map { $0.seq } == [1, 2])

        // Team switch clears previous team workspaces and channels cleanly.
        reducer.switchTeam(to: "team_2", state: &state)
        #expect(state.selectedTeamID == "team_2")
        #expect(state.sharedWorkspaces.isEmpty)
        #expect(state.channelsByWorkspace.isEmpty)
        #expect(state.eventsByChannel.isEmpty)
    }

    @Test func surfaceViewRendersLightAndDarkThemesCleanly() {
        _ = NSApplication.shared
        let client = CollabHTTPClient(
            baseURL: { nil },
            auth: { nil },
            isEnabled: { false }
        )
        let socket = CollabRoomSocket(connector: URLSessionCollabSocketConnector(client: client))
        let store = CollabStore(client: client, socket: socket, isEnabled: true)
        var preview = CollabState(isEnabled: true)
        preview.teams = [CollabTeam(id: "t1", name: "Manaflow")]
        preview.selectedTeamID = "t1"
        preview.privateLocalWorkspaces = [CollabWorkspaceCandidate(id: "local_1", machineID: "local", locality: .local, title: "Scratch")]
        preview.sharedWorkspaces = [CollabSharedWorkspace(id: "remote_ws_01", remoteWorkspaceID: "remote_ws_01", displayName: "Staging", role: .owner)]
        preview.selectedWorkspaceID = "remote_ws_01"
        preview.channelsByWorkspace["remote_ws_01"] = [CollabChannel(id: "chan_general", workspaceID: "remote_ws_01", name: "general", unreadCount: 0)]
        preview.selectedChannelID = "chan_general"
        store.applyPreviewState(preview)

        let stage = CollabChannelStageView(store: store)
        stage.frame = NSRect(x: 0, y: 0, width: 760, height: 560)
        stage.appearance = NSAppearance(named: .aqua)
        stage.renderNow()
        stage.appearance = NSAppearance(named: .darkAqua)
        stage.setShareSheetVisible(true)
        stage.renderNow()
        #expect(stage.bounds.width == 760)

        let header = CollabSidebarTeamHeaderView(frame: NSRect(x: 0, y: 0, width: 215, height: 32))
        header.update(state: preview)
        header.layoutSubtreeIfNeeded()
        #expect(!header.isHidden)
        header.frame = NSRect(x: 0, y: 0, width: 320, height: 32)
        header.layoutSubtreeIfNeeded()
        #expect(header.fittingSize.height == 32)
    }
}
