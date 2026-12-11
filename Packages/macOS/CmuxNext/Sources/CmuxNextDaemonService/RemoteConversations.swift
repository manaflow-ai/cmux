public import CmuxNextDaemon

/// Chats of another computer in this workspace (remote-spaces-DESIGN.md D3): the chat is a detached conversation on that
/// computer (`detached-conversations-v1`), the workspace's computer holds one remote-object reference to it
/// (`new-remote-tab`, kind `conversation`), and the app attaches over that computer's connection by the conversation's
/// surface there.
public enum RemoteConversations {
    /// Makes the reference tab in `pane` of `home` (with `split`, in a new pane split from it) and the detached
    /// conversation on `machine` at once, under one id chosen here. A refusal on either side takes the other back where
    /// it can: a reference with no conversation closes; a conversation with no reference stays as an unused row there.
    /// Answers the reference tab's key and surface, and the event sequence its reply came after.
    @MainActor
    public static func create(on home: DaemonService, machine: ConnectedMachine, sessionName: String, pane: PaneID,
                              split: ConversationTabSplit?) async throws -> (key: String, surface: SurfaceID, sequence: UInt64?) {
        guard let homeConnection = home.connection else { throw DaemonError.notConnected }
        let ref = RemoteTerminalRef(sessionID: machine.session, conversationID: TerminalID.generate(), sessionName: sessionName)
        let target = try await home.store.daemonTarget(pane)
        let connection = machine.connection
        let detached = Task { try await connection.newDetachedConversation(id: ref.objectID) }
        let shown: NewRemoteTabRequest.Response
        do {
            shown = try await homeConnection.newRemoteTab(ref, in: target, split: split)
        } catch {
            detached.cancel()
            throw error
        }
        if case .failure(let error) = await detached.result {
            _ = try? await homeConnection.closeTab(shown.surface)
            throw error
        }
        return (shown.tabKey, shown.surface, await homeConnection.eventSequence())
    }
}

/// The detached conversation a chat tab shows when the tab is a reference to another computer's chat: resolved on that
/// computer's connection to the conversation's surface there (what every `agent-session-*` verb takes) and its session
/// once started. Empty for any other tab, whose own surface is its chat's.
public struct RemoteConversationTarget: Sendable {
    let id: String?
    let connection: DaemonConnection?

    /// The target of `tab` when it references a conversation on `daemon`'s session.
    @MainActor public init(_ tab: TabModel?, on daemon: DaemonService) {
        let ref = tab?.remote.flatMap { $0.kind == .conversation && $0.sessionID == daemon.identity?.sessionID ? $0 : nil }
        id = ref?.objectID
        connection = ref == nil ? nil : daemon.connection
    }

    /// Whether the tab references another computer's conversation.
    public var isRemote: Bool { id != nil }

    /// The conversation's surface and session on its computer; nil when the tab references none.
    public func resolve() async throws -> (surface: UInt64, session: String?)? {
        guard let id else { return nil }
        guard let connection else { throw DaemonError.notConnected }
        let found = try await connection.detachedConversation(id: id)
        return (found.surface.rawValue, found.session)
    }
}
