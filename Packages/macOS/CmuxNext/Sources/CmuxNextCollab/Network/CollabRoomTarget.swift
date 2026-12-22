public import Foundation

/// Target room address for a `/v1/collab` WebSocket connection.
public nonisolated enum CollabRoomTarget: Sendable, Hashable {
    /// Section 9 primary project-thread room scoped to one independently authorized linked remote workspace.
    case projectThread(projectID: String, channelID: String, threadID: String, workspaceID: String)
    /// Legacy v1 workspace-channel room (`contract.md` §4).
    case legacyChannel(workspaceID: String, channelID: String)

    /// Workspace identifier for revocation/membership tracking.
    public var workspaceID: String {
        switch self {
        case let .projectThread(_, _, _, workspaceID): workspaceID
        case let .legacyChannel(workspaceID, _): workspaceID
        }
    }

    /// Channel identifier for event/presence routing.
    public var channelID: String {
        switch self {
        case let .projectThread(_, channelID, _, _): channelID
        case let .legacyChannel(_, channelID): channelID
        }
    }
}
