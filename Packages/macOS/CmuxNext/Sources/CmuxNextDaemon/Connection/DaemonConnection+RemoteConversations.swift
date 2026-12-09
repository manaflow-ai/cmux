import Foundation

/// Chats of one session shown in another session's layout: the detached conversation on the chat's session
/// (`detached-conversations-v1`) and its reference tab on the workspace's session (`remote-object-tabs-v1`).
extension DaemonConnection {
    /// Whether this daemon makes and answers detached conversations.
    public var servesDetachedConversations: Bool {
        identity?.supports(DaemonCapability.detachedConversations.rawValue) == true
    }

    /// Whether this daemon stores a remote-object reference of any kind (`new-remote-tab`).
    public var servesRemoteObjectTabs: Bool {
        identity?.supports(DaemonCapability.remoteObjectTabs.rawValue) == true
    }

    /// A reference tab for `ref` in `pane` (the workspace's session); with `split`, in a new pane split from `pane`.
    @discardableResult
    public func newRemoteTab(_ ref: RemoteTerminalRef, in pane: PaneID?, title: String? = nil, size: CellSize? = nil,
                             split: ConversationTabSplit? = nil) async throws -> NewRemoteTabRequest.Response {
        guard servesRemoteObjectTabs else { throw DaemonError.missingCapabilities([DaemonCapability.remoteObjectTabs.rawValue]) }
        return try await request(NewRemoteTabRequest(ref, pane: pane, title: title, size: size, split: split))
    }

    /// A new detached conversation under `id` (chosen by the caller, so its reference tab can show first); the same id
    /// again answers the one already made.
    public func newDetachedConversation(id: String, harness: String? = nil) async throws -> DetachedConversation {
        guard servesDetachedConversations else { throw DaemonError.missingCapabilities([DaemonCapability.detachedConversations.rawValue]) }
        return try await request(NewDetachedConversationRequest(id: id, harness: harness))
    }

    /// Detached conversation `id` as this session holds it now: its surface handle and its session once started.
    public func detachedConversation(id: String) async throws -> DetachedConversation {
        guard servesDetachedConversations else { throw DaemonError.missingCapabilities([DaemonCapability.detachedConversations.rawValue]) }
        return try await request(DetachedConversationRequest(id: id))
    }
}
