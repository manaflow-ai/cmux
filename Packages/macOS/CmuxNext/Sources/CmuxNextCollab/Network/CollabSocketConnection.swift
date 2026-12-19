public import Foundation

/// One open text WebSocket connection to a `/v1/collab` channel room.
public nonisolated protocol CollabSocketConnection: Sendable {
    /// Reads the next UTF-8 text frame; throws when the connection closes.
    func receive() async throws -> String
    /// Sends a UTF-8 JSON text frame.
    func send(_ text: String) async throws
    /// Closes the socket cleanly.
    func close()
}

/// Opens a freshly authenticated `/v1/collab` channel WebSocket at an optional backfill cursor (`after=<seq>`).
public nonisolated protocol CollabSocketConnector: Sendable {
    /// Connects to the channel room requesting ordered backfill after `afterSeq` when greater than zero.
    func connect(workspaceID: String, channelID: String, afterSeq: Int64) async throws -> any CollabSocketConnection
}

/// Carries a WebSocket close code reported by the remote peer (for example `1008` on revocation).
public nonisolated struct CollabSocketClosed: Error, Equatable, Sendable {
    /// RFC 6455 close status code.
    public var code: Int

    /// Creates a close error with status `code`.
    public init(code: Int) { self.code = code }
}
