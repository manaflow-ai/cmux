public import CmuxNextControl
import CmuxNextSettings
import Foundation

/// Registers `#if DEBUG || CMUX_BENCH_HOOKS` verification routes for the isolated Teams Collaboration module.
/// Zero routes exist in Release builds, and nothing runs while `labs.teamsCollab` is off.
@MainActor
public enum CollabControl {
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
        switch action {
        case "status":
            return statusReport(host)
        case "enable":
            let baseURL = params["base_url"]?.stringValue.flatMap(URL.init(string:))
            let token = params["token"]?.stringValue
            let teamID = params["team_id"]?.stringValue
            let auth = token.map { CollabAuthContext(bearerToken: $0, teamID: teamID) }
            host.setDebugOverride(enabled: true, baseURL: baseURL, auth: auth)
            if params["refresh"]?.boolValue == true {
                await host.store.refresh()
            }
            return statusReport(host)
        case "disable":
            host.setDebugOverride(enabled: false, baseURL: nil, auth: nil)
            host.leavePage()
            return statusReport(host)
        case "show":
            guard host.isEnabled else {
                return .object(["error": .string("collab is disabled")])
            }
            host.showPage()
            host.renderNow()
            return statusReport(host)
        case "hide":
            host.leavePage()
            return statusReport(host)
        case "seed_preview":
            let variant = params["variant"]?.stringValue ?? "active"
            host.setDebugOverride(enabled: true)
            host.store.applyPreviewState(makePreviewState(variant: variant))
            host.showPage()
            host.setShareSheetVisible(variant == "share_sheet")
            host.renderNow()
            return statusReport(host)
        case "send_message":
            guard let text = params["text"]?.stringValue else {
                return .object(["error": .string("missing text")])
            }
            do {
                _ = try await host.store.sendMessage(text)
                return statusReport(host)
            } catch {
                return .object(["error": .string(String(describing: error))])
            }
        default:
            return .object(["error": .string("unknown debug.collab action: \(action)")])
        }
    }

    private static func statusReport(_ host: CollabHost) -> JSONValue {
        let state = host.store.state
        let connectionLabel: String = switch state.connectionState {
        case .disabled: "disabled"
        case .idle: "idle"
        case .connecting: "connecting"
        case let .connected(epoch): "connected(epoch=\(epoch))"
        case let .reconnecting(attempt, _): "reconnecting(attempt=\(attempt))"
        case let .revoked(reason, _): "revoked(\(reason))"
        }
        return .object([
            "enabled": .bool(state.isEnabled),
            "connection": .string(connectionLabel),
            "team_count": .number(Double(state.teams.count)),
            "selected_team": state.selectedTeamID.map(JSONValue.string) ?? .null,
            "shared_workspace_count": .number(Double(state.sharedWorkspaces.count)),
            "selected_workspace": state.selectedWorkspaceID.map(JSONValue.string) ?? .null,
            "selected_channel": state.selectedChannelID.map(JSONValue.string) ?? .null,
            "event_count": .number(Double(state.activeEvents.count)),
            "presence_count": .number(Double(state.activePresence.count)),
            "unread_total": .number(Double(state.totalUnreadCount)),
            "revoked_banner": state.revokedBanner.map(JSONValue.string) ?? .null,
            "last_error": state.lastError.map(JSONValue.string) ?? .null,
        ])
    }

    private static func makePreviewState(variant: String) -> CollabState {
        let now = Date()
        var state = CollabState(isEnabled: true)
        state.currentUserID = "user_a"
        state.currentUserDisplayName = "Alice"
        state.teams = [
            CollabTeam(id: "team_manaflow", name: "Manaflow Core", unreadCount: 3),
            CollabTeam(id: "team_infra", name: "Cloud Fleet", unreadCount: 0),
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
            role: .viewer,
            memberEpoch: 1,
            createdAt: now.addingTimeInterval(-7200)
        )
        state.sharedWorkspaces = [ws1, ws2]
        state.selectedWorkspaceID = ws1.id
        state.channelsByWorkspace[ws1.id] = [
            CollabChannel(id: "chan_general", workspaceID: ws1.id, name: "general", latestSeq: 4, lastReadSeq: 4, unreadCount: 0),
            CollabChannel(id: "chan_deploys", workspaceID: ws1.id, name: "deploys", latestSeq: 12, lastReadSeq: 10, unreadCount: 2),
        ]
        state.channelsByWorkspace[ws2.id] = [
            CollabChannel(id: "chan_canary", workspaceID: ws2.id, name: "canary-alerts", latestSeq: 3, lastReadSeq: 2, unreadCount: 1),
        ]
        state.selectedChannelID = "chan_general"
        let key = CollabChannelKey(workspaceID: ws1.id, channelID: "chan_general")
        state.eventsByChannel[key] = [
            CollabChannelEvent(
                id: "evt_01", seq: 1, idempotencyKey: "msg-a-01", kind: .message,
                actorID: "user_a", actorDisplayName: "Alice",
                body: .message(text: "Shared remote_ws_01 explicitly as editor — channel history and focus events only, no terminal input."),
                createdAt: now.addingTimeInterval(-420)
            ),
            CollabChannelEvent(
                id: "evt_02", seq: 2, idempotencyKey: "msg-b-01", kind: .message,
                actorID: "user_b", actorDisplayName: "Bob",
                body: .message(text: "Joined #general and synced back to seq #1. Checking the worker route contract next."),
                createdAt: now.addingTimeInterval(-240)
            ),
            CollabChannelEvent(
                id: "evt_03", seq: 3, idempotencyKey: "collab-b-01", kind: .collaboration,
                actorID: "user_b", actorDisplayName: "Bob",
                body: .collaboration(CollabCollaborationBody(resourceID: "doc_01", operation: "selection", selection: .init(start: 4, end: 9))),
                createdAt: now.addingTimeInterval(-120)
            ),
            CollabChannelEvent(
                id: "evt_04", seq: 4, idempotencyKey: "msg-a-02", kind: .message,
                actorID: "user_a", actorDisplayName: "Alice",
                body: .message(text: "Looks clean — keeping local scratchpad and private remote boxes untouched."),
                createdAt: now.addingTimeInterval(-30)
            ),
        ]
        state.cursorByChannel[key] = 4
        if isRevoked {
            state.connectionState = .revoked(reason: "membership_revoked", memberEpoch: 2)
            state.revokedBanner = "Access revoked (membership_revoked)"
            state.presenceByChannel[key] = []
        } else {
            state.connectionState = .connected(memberEpoch: 1)
            state.presenceByChannel[key] = [
                CollabPresenceMember(id: "user_a", displayName: "Alice", state: .online),
                CollabPresenceMember(id: "user_b", displayName: "Bob", state: .online),
                CollabPresenceMember(id: "user_d", displayName: "Dana", state: .away),
            ]
        }
        return state
    }
    #endif
}
