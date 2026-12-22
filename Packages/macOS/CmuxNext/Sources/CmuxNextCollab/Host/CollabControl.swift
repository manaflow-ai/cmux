public import CmuxNextControl
import CmuxNextSettings
import CoreGraphics
import Foundation

/// Registers `#if DEBUG || CMUX_BENCH_HOOKS` verification routes for the isolated Teams Collaboration module.
/// Zero routes exist in Release builds, and nothing runs while `labs.teamsCollab` is off.
@MainActor
public struct CollabControl {
    public init() {}
    public static func register(on router: ControlRouter?, host: CollabHost) {
        #if DEBUG || CMUX_BENCH_HOOKS
        router?.register([
            .async("debug.collab") { [weak host] call in
                guard let host else { return .null }
                return await handle(call.params, host: host)
            }.withDeadline(.fixed(.seconds(20))),
        ])
        #endif
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    private static func handle(_ params: [String: JSONValue], host: CollabHost) async -> JSONValue {
        let action = params["action"]?.stringValue ?? "status"
        if let width = params["sidebar_width"]?.doubleValue {
            _ = host.setSidebarWidth(CGFloat(width))
        }
        switch action {
        case "status":
            return statusReport(host)
        case "set_sidebar_width":
            let width = params["width"]?.doubleValue.map { CGFloat($0) }
            let applied = host.setSidebarWidth(width)
            host.renderNow()
            var report = statusFields(host)
            report["sidebar_width"] = applied.map { JSONValue.number(Double($0)) } ?? .null
            return .object(report)
        case "enable":
            let baseURL = params["base_url"]?.stringValue.flatMap(URL.init(string:))
            let token = params["token"]?.stringValue
            let teamID = params["team_id"]?.stringValue
            let auth = token.map { CollabAuthContext(bearerToken: $0, teamID: teamID) }
            let sidebarVariant = params["sidebar_variant"]?.stringValue.flatMap(CollabSidebarVariant.init(rawValue:)) ?? .integrated
            host.setDebugOverride(enabled: true, variant: sidebarVariant, baseURL: baseURL, auth: auth)
            if params["refresh"]?.boolValue == true {
                await host.store.refresh()
            }
            host.renderNow()
            return statusReport(host)
        case "disable":
            host.setDebugOverride(enabled: false, variant: .off, baseURL: nil, auth: nil)
            host.leavePage()
            host.renderNow()
            return statusReport(host)
        case "set_variant":
            guard let raw = params["variant"]?.stringValue,
                  let variant = CollabSidebarVariant(rawValue: raw) else {
                return .object(["error": .string("invalid variant (expected off|integrated|compact|quiet)")])
            }
            await host.commitVariant(variant)
            host.renderNow()
            return statusReport(host)
        case "preview_variant":
            let raw = params["variant"]?.stringValue
            let variant = raw.flatMap(CollabSidebarVariant.init(rawValue:))
            host.setPreviewVariant(variant)
            host.renderNow()
            return statusReport(host)
        case "show":
            guard host.isEnabled else { return .object(["error": .string("collab is disabled")]) }
            host.showPage()
            host.renderNow()
            return statusReport(host)
        case "hide":
            host.leavePage()
            host.renderNow()
            return statusReport(host)
        case "seed_preview":
            let variant = params["variant"]?.stringValue ?? "active"
            let sidebarVariant = params["sidebar_variant"]?.stringValue.flatMap(CollabSidebarVariant.init(rawValue:)) ?? .integrated
            host.setDebugOverride(enabled: sidebarVariant.isEnabled, variant: sidebarVariant)
            host.store.applyPreviewState(makePreviewState(variant: variant, sidebarVariant: sidebarVariant))
            if variant == "workspace_panes" || !sidebarVariant.isEnabled {
                host.leavePage()
            } else {
                host.showPage()
            }
            host.setShareSheetVisible(variant == "share_sheet")
            host.renderNow()
            return statusReport(host)
        case "open_thread":
            guard let wsID = params["workspace_id"]?.stringValue ?? host.store.state.selectedWorkspaceID,
                  let chID = params["channel_id"]?.stringValue ?? host.store.state.selectedChannelID,
                  let thrID = params["thread_id"]?.stringValue else {
                return .object(["error": .string("missing thread_id")])
            }
            await host.store.openThread(workspaceID: wsID, channelID: chID, threadID: thrID)
            host.showPage()
            host.renderNow()
            return statusReport(host)
        case "send_message":
            guard let text = params["text"]?.stringValue else {
                return .object(["error": .string("missing text")])
            }
            do {
                _ = try await host.store.sendThreadMessage(text)
                host.renderNow()
                return statusReport(host)
            } catch {
                return .object(["error": .string(String(describing: error))])
            }
        default:
            return .object(["error": .string("unknown debug.collab action: \(action)")])
        }
    }

    private static func statusReport(_ host: CollabHost) -> JSONValue {
        .object(statusFields(host))
    }

    private static func statusFields(_ host: CollabHost) -> [String: JSONValue] {
        let state = host.store.state
        let connectionLabel: String = switch state.connectionState {
        case .disabled: "disabled"
        case .idle: "idle"
        case .connecting: "connecting"
        case let .connected(epoch): "connected(epoch=\(epoch))"
        case let .reconnecting(attempt, _): "reconnecting(attempt=\(attempt))"
        case let .revoked(reason, _): "revoked(\(reason))"
        }
        return [
            "enabled": .bool(state.isEnabled),
            "variant": .string(state.sidebarVariant.rawValue),
            "persisted_variant": .string(host.persistedVariant.rawValue),
            "active_variant": .string(host.activeVariant.rawValue),
            "palette_choices": .array(CollabSidebarVariant.allCases.map { .string($0.rawValue) }),
            "connection": .string(connectionLabel),
            "team_count": .number(Double(state.teams.count)),
            "selected_team": state.selectedTeamID.map(JSONValue.string) ?? .null,
            "shared_workspace_count": .number(Double(state.sharedWorkspaces.count)),
            "selected_workspace": state.selectedWorkspaceID.map(JSONValue.string) ?? .null,
            "selected_channel": state.selectedChannelID.map(JSONValue.string) ?? .null,
            "selected_thread": state.selectedThreadID.map(JSONValue.string) ?? .null,
            "chief_context_id": state.activeChiefContext.map { .string($0.contextID) } ?? .null,
            "event_count": .number(Double(state.visibleStageEvents.count)),
            "presence_count": .number(Double(state.activePresence.count)),
            "unread_total": .number(Double(state.totalUnreadCount)),
            "dock_unread": .number(Double(host.dockUnreadCount)),
            "sidebar_width": host.setSidebarWidth(nil).map { JSONValue.number(Double($0)) } ?? .null,
            "revoked_banner": state.revokedBanner.map(JSONValue.string) ?? .null,
            "last_error": state.lastError.map(JSONValue.string) ?? .null,
        ]
    }

    private static func makePreviewState(variant: String, sidebarVariant: CollabSidebarVariant = .integrated) -> CollabState {
        let now = Date()
        var state = CollabState(isEnabled: sidebarVariant.isEnabled, sidebarVariant: sidebarVariant)
        state.currentUserID = "user_a"
        state.currentUserDisplayName = "Alice"
        state.teams = [
            CollabTeam(id: "team_manaflow", name: "Manaflow Core", unreadCount: 3),
            CollabTeam(id: "team_infra", name: "Cloud Fleet", unreadCount: 1),
        ]
        state.selectedTeamID = "team_manaflow"
        state.privateLocalWorkspaces = [
            CollabWorkspaceCandidate(id: "local_ws_notes", machineID: "local", locality: .local, title: "Local scratchpad"),
            CollabWorkspaceCandidate(id: "local_ws_dotfiles", machineID: "local", locality: .local, title: "Dotfiles & keys"),
        ]
        state.privateRemoteWorkspaces = [
            CollabWorkspaceCandidate(id: "remote_ws_02", machineID: "ssh-devbox", locality: .remote, title: "gpu-eval-box", remoteHostLabel: "ssh-devbox"),
        ]
        let isRevoked = variant == "revoked"
        let ws1 = CollabSharedWorkspace(
            id: "remote_ws_01",
            remoteWorkspaceID: "remote_ws_01",
            displayName: "cmux-platform staging",
            role: isRevoked ? .editor : .owner,
            memberEpoch: isRevoked ? 2 : 1,
            createdAt: now.addingTimeInterval(-3600),
            shares: [
                CollabWorkspaceShare(workspaceID: "remote_ws_01", userID: "user_b", role: .editor, memberEpoch: 1, createdAt: now.addingTimeInterval(-1800)),
            ],
            isRevoked: isRevoked,
            revokedReason: isRevoked ? "membership_revoked" : nil
        )
        let ws2 = CollabSharedWorkspace(
            id: "remote_ws_03",
            remoteWorkspaceID: "remote_ws_03",
            displayName: "api-worker canary",
            role: .editor,
            memberEpoch: 1,
            createdAt: now.addingTimeInterval(-7200)
        )
        state.sharedWorkspaces = [ws1, ws2]
        state.selectedWorkspaceID = ws1.id

        let platformChannel = CollabChannel(
            id: "chan_platform",
            workspaceID: ws1.id,
            name: "platform",
            kind: .project,
            linkedWorkspaceIDs: [ws1.id, ws2.id],
            threads: [
                CollabThreadSummary(id: "thr_worker", channelID: "chan_platform", title: "Worker migration", parentEventID: "evt_01", replyCount: 2, unreadCount: 1, lastActivityAt: now.addingTimeInterval(-90)),
                CollabThreadSummary(id: "thr_epoch", channelID: "chan_platform", title: "Epoch revocation checks", parentEventID: "evt_02", replyCount: 1, unreadCount: 0, lastActivityAt: now.addingTimeInterval(-300)),
            ],
            chiefContext: CollabChannelChiefContext(
                contextID: "chief_ctx_platform",
                displayName: "Chief (#platform)",
                scopeSummary: "Isolated to #platform threads and 2 linked remote workspaces. Local workspaces stay private.",
                status: .idle,
                linkedWorkspaceIDs: [ws1.id, ws2.id],
                lastUpdatedAt: now.addingTimeInterval(-45)
            ),
            latestSeq: 5,
            lastReadSeq: 5,
            unreadCount: 0
        )
        let releaseChannel = CollabChannel(
            id: "chan_release",
            workspaceID: ws1.id,
            name: "release-ops",
            kind: .project,
            linkedWorkspaceIDs: [ws2.id],
            threads: [
                CollabThreadSummary(id: "thr_canary", channelID: "chan_release", title: "Canary verification", replyCount: 3, unreadCount: 2, lastActivityAt: now.addingTimeInterval(-120)),
            ],
            chiefContext: CollabChannelChiefContext(
                contextID: "chief_ctx_release_ops",
                displayName: "Chief (#release-ops)",
                scopeSummary: "Isolated to #release-ops canary rollout checks and api-worker canary.",
                status: .working,
                linkedWorkspaceIDs: [ws2.id],
                lastUpdatedAt: now.addingTimeInterval(-60)
            ),
            latestSeq: 12,
            lastReadSeq: 12,
            unreadCount: 0
        )
        state.channelsByWorkspace[ws1.id] = [platformChannel, releaseChannel]
        state.channelsByWorkspace[ws2.id] = []
        state.selectedChannelID = platformChannel.id
        let platformKey = CollabChannelKey(workspaceID: ws1.id, channelID: platformChannel.id)
        let releaseKey = CollabChannelKey(workspaceID: ws1.id, channelID: releaseChannel.id)
        state.expandedChannelKeys = [platformKey]
        state.chiefContextVisible = true

        if variant == "thread" {
            state.selectedThreadID = "thr_worker"
            state.activeSurface = .thread("thr_worker")
        } else if variant == "workspace_panes" {
            state.activeSurface = .workspacePanes(ws1.id)
        } else {
            state.activeSurface = .channelChat
        }

        state.eventsByChannel[platformKey] = [
            CollabChannelEvent(
                id: "evt_01", seq: 1, idempotencyKey: "msg-a-01", kind: .message,
                actorID: "user_a", actorDisplayName: "Alice",
                body: .message(text: "Linked cmux-platform staging and api-worker canary under #platform — explicit remote shares only, local workspaces stay private."),
                createdAt: now.addingTimeInterval(-420)
            ),
            CollabChannelEvent(
                id: "evt_02", seq: 2, idempotencyKey: "msg-b-01", kind: .message,
                actorID: "user_b", actorDisplayName: "Bob",
                body: .message(text: "Synced back to seq #1. Checking the Worker migration thread and verifying member_epoch enforcement."),
                createdAt: now.addingTimeInterval(-240)
            ),
            CollabChannelEvent(
                id: "evt_03", seq: 3, idempotencyKey: "collab-b-01", kind: .collaboration,
                actorID: "user_b", actorDisplayName: "Bob",
                body: .collaboration(CollabCollaborationBody(resourceID: "doc_01", operation: "selection", selection: .init(start: 4, end: 9))),
                createdAt: now.addingTimeInterval(-180)
            ),
            CollabChannelEvent(
                id: "evt_04", seq: 4, idempotencyKey: "chief-platform-01", kind: .message,
                actorID: "chief_ctx_platform", actorDisplayName: "Chief (#platform)",
                isChiefActor: true,
                body: .message(text: "Tracking #platform (2 linked remote workspaces, 2 active threads). No local workspace or terminal state is included in this context."),
                createdAt: now.addingTimeInterval(-95)
            ),
            CollabChannelEvent(
                id: "evt_05", seq: 5, idempotencyKey: "thr-worker-01", kind: .message,
                actorID: "user_b", actorDisplayName: "Bob",
                threadID: "thr_worker",
                body: .message(text: "Durable Object room hash isolates tenant + workspace + channel. Ready for live capture test."),
                createdAt: now.addingTimeInterval(-60)
            ),
            CollabChannelEvent(
                id: "evt_06", seq: 6, idempotencyKey: "thr-worker-02", kind: .message,
                actorID: "chief_ctx_platform", actorDisplayName: "Chief (#platform)",
                threadID: "thr_worker",
                isChiefActor: true,
                body: .message(text: "Thread summary: Worker migration keeps HTTP POST /events durable and rejects WS append with collab.append_via_http."),
                createdAt: now.addingTimeInterval(-25)
            ),
        ]
        state.cursorByChannel[platformKey] = 6
        if isRevoked {
            state.connectionState = .revoked(reason: "membership_revoked", memberEpoch: 2)
            state.revokedBanner = "Access revoked (membership_revoked)"
            state.presenceByChannel[platformKey] = []
        } else {
            state.connectionState = .connected(memberEpoch: 1)
            state.presenceByChannel[platformKey] = [
                CollabPresenceMember(id: "user_a", displayName: "Alice", state: .online, channelID: platformChannel.id, workspaceID: ws1.id),
                CollabPresenceMember(id: "user_b", displayName: "Bob", state: .online, channelID: platformChannel.id, threadID: "thr_worker", workspaceID: ws1.id),
                CollabPresenceMember(id: "user_d", displayName: "Dana", state: .away, channelID: platformChannel.id, workspaceID: ws2.id),
            ]
            state.presenceByChannel[releaseKey] = [
                CollabPresenceMember(id: "user_d", displayName: "Dana", state: .online, channelID: releaseChannel.id, workspaceID: ws2.id),
            ]
        }
        return state
    }
    #endif
}
