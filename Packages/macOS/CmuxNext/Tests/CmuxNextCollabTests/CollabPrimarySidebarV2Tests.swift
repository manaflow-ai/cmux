import AppKit
import CmuxNextCollab
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Verifies the v2 blended native primary-sidebar projection: project channels expanding to threads and multiple
/// linked remote workspaces, isolated per-channel Chief contexts, quiet presence, unread counts, local privacy,
/// and strict v1/v2 wire compatibility.
@Suite("CollabPrimarySidebarV2Tests")
struct CollabPrimarySidebarV2Tests {
    @Test("Disabled flag projects zero sidebar sections, zero items, and zero Dock unread")
    func disabledProjectsNothing() {
        var state = CollabState(isEnabled: false)
        state.sharedWorkspaces = [
            CollabSharedWorkspace(id: "remote_ws_01", remoteWorkspaceID: "remote_ws_01", displayName: "Staging", role: .owner, memberEpoch: 1),
        ]
        state.channelsByWorkspace["remote_ws_01"] = [
            CollabChannel(id: "chan_platform", workspaceID: "remote_ws_01", name: "platform", unreadCount: 4),
        ]

        let projected = CollabSidebarProjection.project(state: state, isShowingCollabPage: true)
        #expect(projected.sections.isEmpty)
        #expect(projected.itemInfos.isEmpty)
        #expect(projected.selectedItem == nil)
    }

    @Test("Project channel expands to nested threads and multiple explicitly shared remote workspaces while blocking local workspaces")
    func projectChannelTreeAndLocalPrivacy() {
        var state = CollabState(isEnabled: true)
        state.privateLocalWorkspaces = [
            CollabWorkspaceCandidate(id: "local_secret_ws", machineID: "local", locality: .local, title: "Local Secrets"),
        ]
        let ws1 = CollabSharedWorkspace(id: "remote_ws_01", remoteWorkspaceID: "remote_ws_01", displayName: "cmux-platform staging", role: .owner, memberEpoch: 2)
        let ws2 = CollabSharedWorkspace(id: "remote_ws_03", remoteWorkspaceID: "remote_ws_03", displayName: "api-worker canary", role: .editor, memberEpoch: 1)
        state.sharedWorkspaces = [ws1, ws2]
        state.selectedWorkspaceID = ws1.id

        // Even if linked_workspace_ids includes a local workspace ID or an unshared workspace ID, projection must drop both.
        let channel = CollabChannel(
            id: "chan_platform",
            workspaceID: ws1.id,
            name: "platform",
            kind: .project,
            linkedWorkspaceIDs: [ws1.id, ws2.id, "local_secret_ws", "unshared_remote_99"],
            threads: [
                CollabThreadSummary(id: "thr_worker", channelID: "chan_platform", title: "Worker migration", replyCount: 2, unreadCount: 1),
                CollabThreadSummary(id: "thr_epoch", channelID: "chan_platform", title: "Epoch checks", replyCount: 1, unreadCount: 0),
            ],
            unreadCount: 2
        )
        state.channelsByWorkspace[ws1.id] = [channel]
        state.selectedChannelID = channel.id
        let key = CollabChannelKey(workspaceID: ws1.id, channelID: channel.id)
        state.expandedChannelKeys = [key]
        state.presenceByChannel[key] = [
            CollabPresenceMember(id: "user_b", displayName: "Bob", state: .online, channelID: channel.id, threadID: "thr_worker", workspaceID: ws1.id),
        ]

        let projected = CollabSidebarProjection.project(state: state, isShowingCollabPage: true)
        #expect(projected.sections.count == 1)
        guard case let .group(group)? = projected.sections.first?.nodes.first else {
            Issue.record("Expected selectable project-channel SidebarGroup")
            return
        }
        #expect(group.isSelectableRow)
        #expect(!group.isCollapsed)
        #expect(group.name == "platform")
        #expect(group.explicitUnreadCount == 3) // 2 channel unread + 1 thread unread
        #expect(group.presence.count == 1)
        // 2 threads + 2 authorized linked remote workspaces (local_secret_ws and unshared_remote_99 excluded)
        #expect(group.items.count == 4)
        #expect(group.items.map(\.item.title) == [
            "Worker migration",
            "Epoch checks",
            "cmux-platform staging",
            "api-worker canary",
        ])

        // Channel selection highlights the channel group; thread selection highlights the thread item; workspace panes yields nil.
        #expect(projected.selectedItem == .group(group.id))
        state.activeSurface = .thread("thr_worker")
        state.selectedThreadID = "thr_worker"
        let threadProjected = CollabSidebarProjection.project(state: state, isShowingCollabPage: true)
        #expect(threadProjected.selectedItem == .topItem(CollabSidebarIDs.threadItemID(workspaceID: ws1.id, channelID: channel.id, threadID: "thr_worker")))
        state.activeSurface = .workspacePanes(ws1.id)
        let panesProjected = CollabSidebarProjection.project(state: state, isShowingCollabPage: true)
        #expect(panesProjected.selectedItem == nil)
    }

    @Test("Each project channel owns an isolated Chief context and thread filtering separates replies")
    func channelChiefIsolationAndThreadFiltering() {
        var state = CollabState(isEnabled: true)
        let ws = CollabSharedWorkspace(id: "remote_ws_01", remoteWorkspaceID: "remote_ws_01", displayName: "Staging", role: .owner, memberEpoch: 1)
        state.sharedWorkspaces = [ws]
        let ch1 = CollabChannel(id: "chan_platform", workspaceID: ws.id, name: "platform", threads: [
            CollabThreadSummary(id: "thr_1", channelID: "chan_platform", title: "Migration", unreadCount: 2),
        ])
        let ch2 = CollabChannel(id: "chan_release", workspaceID: ws.id, name: "release-ops")
        state.channelsByWorkspace[ws.id] = [ch1, ch2]

        let reducer = CollabStateReducer()
        reducer.selectChannel(workspaceID: ws.id, channelID: ch1.id, state: &state)
        let chief1 = state.activeChiefContext
        #expect(chief1?.contextID == "chief_ctx_remote_ws_01_chan_platform")
        #expect(chief1?.displayName == "Chief (#platform)")

        let key1 = CollabChannelKey(workspaceID: ws.id, channelID: ch1.id)
        state.eventsByChannel[key1] = [
            CollabChannelEvent(id: "e1", seq: 1, idempotencyKey: "k1", kind: .message, actorID: "user_a", body: .message(text: "Main channel message")),
            CollabChannelEvent(id: "e2", seq: 2, idempotencyKey: "k2", kind: .message, actorID: "user_b", threadID: "thr_1", body: .message(text: "Thread reply")),
        ]
        #expect(state.visibleStageEvents.map(\.id) == ["e1"])

        reducer.selectChannel(workspaceID: ws.id, channelID: ch1.id, threadID: "thr_1", state: &state)
        #expect(state.visibleStageEvents.map(\.id) == ["e2"])
        #expect(state.channelsByWorkspace[ws.id]?.first?.threads.first?.unreadCount == 0)

        reducer.selectChannel(workspaceID: ws.id, channelID: ch2.id, state: &state)
        let chief2 = state.activeChiefContext
        #expect(chief2?.contextID == "chief_ctx_remote_ws_01_chan_release")
        #expect(chief2?.contextID != chief1?.contextID)
    }

    @Test("Wire codec decodes additive v2 channel, thread, chief_context, and actor_kind fields while preserving strict v1 compatibility")
    func wireCodecV2AdditiveDecoding() throws {
        let codec = CollabWireCodec()
        let v2ChannelsJSON = Data("""
        {
          "channels": [
            {
              "channel_id": "chan_platform",
              "name": "platform",
              "created_at": "2026-12-18T20:00:00.000Z",
              "kind": "project",
              "linked_workspace_ids": ["remote_ws_01", "remote_ws_03"],
              "unread_count": 2,
              "threads": [
                {
                  "thread_id": "thr_worker",
                  "title": "Worker migration",
                  "parent_event_id": "evt_01",
                  "reply_count": 3,
                  "unread_count": 1,
                  "last_activity_at": "2026-12-18T20:14:00.000Z"
                }
              ],
              "chief_context": {
                "context_id": "chief_ctx_platform",
                "display_name": "Chief (#platform)",
                "scope_summary": "Tracks #platform threads only.",
                "status": "working",
                "linked_workspace_ids": ["remote_ws_01", "remote_ws_03"]
              }
            }
          ]
        }
        """.utf8)
        let channels = try codec.decodeChannelsList(v2ChannelsJSON, workspaceID: "remote_ws_01")
        #expect(channels.count == 1)
        let ch = channels[0]
        #expect(ch.kind == .project)
        #expect(ch.linkedWorkspaceIDs == ["remote_ws_01", "remote_ws_03"])
        #expect(ch.threads.count == 1)
        #expect(ch.threads[0].title == "Worker migration")
        #expect(ch.threads[0].unreadCount == 1)
        #expect(ch.resolvedChiefContext.contextID == "chief_ctx_platform")
        #expect(ch.resolvedChiefContext.status == .working)

        let v2EventJSON = Data("""
        {
          "seq": 9,
          "event_id": "evt_09",
          "idempotency_key": "chief-09",
          "kind": "message",
          "actor_id": "chief_ctx_platform",
          "actor_kind": "chief",
          "thread_id": "thr_worker",
          "body": { "text": "Summary ready." },
          "created_at": "2026-12-18T20:15:00.000Z"
        }
        """.utf8)
        let event = try codec.decodeEventResponse(v2EventJSON)
        #expect(event.threadID == "thr_worker")
        #expect(event.isChiefActor)
        #expect(event.messageText == "Summary ready.")

        // Sidebar ID round-trip checks
        #expect(CollabSidebarIDs.parseGroup(CollabSidebarIDs.channelGroupID(workspaceID: "w1", channelID: "c1")) == .channel(workspaceID: "w1", channelID: "c1"))
        #expect(CollabSidebarIDs.parseItem(CollabSidebarIDs.threadItemID(workspaceID: "w1", channelID: "c1", threadID: "t1")) == .thread(workspaceID: "w1", channelID: "c1", threadID: "t1"))
        #expect(CollabSidebarIDs.parseItem(CollabSidebarIDs.linkedWorkspaceItemID(ownerWorkspaceID: "w1", channelID: "c1", remoteWorkspaceID: "w2")) == .linkedWorkspace(ownerWorkspaceID: "w1", channelID: "c1", remoteWorkspaceID: "w2"))
    }

    @MainActor
    @Test("Selectable project channels never draw opaque block cards and Team Header fits full team name at wide widths")
    func selectableChannelsSkipOpaqueBlocksAndTeamHeaderFitsName() {
        var state = CollabState(isEnabled: true, sidebarVariant: .integrated)
        state.teams = [CollabTeam(id: "team_manaflow", name: "Manaflow Core", unreadCount: 3)]
        state.selectedTeamID = "team_manaflow"
        let ws = CollabSharedWorkspace(id: "remote_ws_01", remoteWorkspaceID: "remote_ws_01", displayName: "Staging", role: .owner, memberEpoch: 1)
        state.sharedWorkspaces = [ws]
        let chOpen = CollabChannel(
            id: "chan_platform",
            workspaceID: ws.id,
            name: "platform",
            kind: .project,
            linkedWorkspaceIDs: [ws.id],
            threads: [CollabThreadSummary(id: "thr_1", channelID: "chan_platform", title: "Worker migration", unreadCount: 1)],
            unreadCount: 1
        )
        let chClosed = CollabChannel(id: "chan_release", workspaceID: ws.id, name: "release-ops", kind: .project, unreadCount: 2)
        state.channelsByWorkspace[ws.id] = [chOpen, chClosed]
        state.expandedChannelKeys = [CollabChannelKey(workspaceID: ws.id, channelID: chOpen.id)]

        let projected = CollabSidebarProjection.project(state: state, isShowingCollabPage: true)
        let layout = SidebarLayout.make(sections: projected.sections, metrics: .standard)
        var groups: [GroupID: SidebarGroup] = [:]
        for section in projected.sections {
            for node in section.nodes {
                if case let .group(group) = node { groups[group.id] = group }
            }
        }
        let lines = SidebarGroupLine.lines(layout.rows, colors: groups, blocks: true, style: .auto) { row in
            CGRect(x: 8, y: row.y, width: 260, height: row.height)
        }
        // Only the expanded channel gets a slim vertical rail; collapsed channel gets no block or line at all.
        #expect(lines.count == 1)
        #expect(lines[0].group == CollabSidebarIDs.channelGroupID(workspaceID: ws.id, channelID: chOpen.id))
        #expect(lines[0].isBlock == false)
        #expect(lines[0].frame.width < 8)

        // Team switcher header lays out "Manaflow Core" without premature truncation at 320pt.
        let header = CollabSidebarTeamHeaderView(frame: NSRect(x: 0, y: 0, width: 320, height: 32))
        header.update(state: state)
        header.layoutSubtreeIfNeeded()
        #expect(header.fittingSize.height == 32)
        let nameField = header.subviews.flatMap(\.subviews).compactMap { $0 as? NSTextField }.first { $0.stringValue == "Manaflow Core" }
        #expect(nameField != nil)
        if let nameField {
            let needed = ceil(nameField.sizeThatFits(NSSize(width: CGFloat.greatestFiniteMagnitude, height: 26)).width)
            #expect(nameField.frame.width >= needed)
        }
    }
}
