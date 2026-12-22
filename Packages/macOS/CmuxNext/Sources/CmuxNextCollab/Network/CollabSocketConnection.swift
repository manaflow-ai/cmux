public import Foundation

/// One open text WebSocket connection to a `/v1/collab` channel or project-thread room.
public nonisolated protocol CollabSocketConnection: Sendable {
    /// Reads the next UTF-8 text frame; throws when the connection closes.
    func receive() async throws -> String
    /// Sends a UTF-8 JSON text frame.
    func send(_ text: String) async throws
    /// Closes the socket cleanly.
    func close()
}

/// Opens a freshly authenticated `/v1/collab` WebSocket at an optional backfill cursor (`after=<seq>`).
public nonisolated protocol CollabSocketConnector: Sendable {
    /// Connects to a legacy v1 workspace-channel room requesting ordered backfill after `afterSeq`.
    func connect(workspaceID: String, channelID: String, afterSeq: Int64) async throws -> any CollabSocketConnection
    /// Connects to a Section 9 project-thread room or legacy workspace-channel room.
    func connect(target: CollabRoomTarget, afterSeq: Int64) async throws -> any CollabSocketConnection
}

public nonisolated extension CollabSocketConnector {
    func connect(target: CollabRoomTarget, afterSeq: Int64) async throws -> any CollabSocketConnection {
        switch target {
        case let .legacyChannel(workspaceID, channelID):
            return try await connect(workspaceID: workspaceID, channelID: channelID, afterSeq: afterSeq)
        case let .projectThread(_, channelID, _, workspaceID):
            return try await connect(workspaceID: workspaceID, channelID: channelID, afterSeq: afterSeq)
        }
    }
}

/// Carries a WebSocket close code reported by the remote peer (for example `1008` on revocation).
public nonisolated struct CollabSocketClosed: Error, Equatable, Sendable {
    /// RFC 6455 close status code.
    public var code: Int

    /// Creates a close error with status `code`.
    public init(code: Int) { self.code = code }
}
