public import CmuxNextActions
public import CmuxNextDaemon
public import CmuxNextDaemonService

/// The one close path for workspaces the user closes (close, close others,
/// above, below, sidebar group, palette). A daemon with `batch-close-v1`
/// closes the workspace and ends its terminals in one commit
/// (`close-workspace` with `end_terminals`, which spares a terminal that is
/// kept or shown in another workspace): no reopen exists for a closed
/// workspace, so its terminals need not wait out the reap grace period. A
/// daemon with only `terminal-reap-v1` detaches them and reaps them later;
/// an older daemon gets each shown terminal closed first.
public struct WorkspaceClose {
    public init() {}
    public typealias Terminal = (id: TerminalID, incarnation: TerminalIncarnation?)

    /// Told of every workspace a close path is about to close (the App
    /// releases its remote-terminal tabs' terminals, data-model.md 1.2b).
    @MainActor public static var willClose: ((WorkspaceModel) -> Void)?

    /// Every close path calls this right before closing `workspace`: it
    /// tells `willClose`, and returns the PTY terminals to close before the
    /// workspace, only for a daemon that neither batch-closes nor reaps
    /// detached terminals.
    @MainActor
    public static func closing(_ workspace: WorkspaceModel, on daemon: DaemonService) -> [Terminal] {
        willClose?(workspace)
        guard !daemon.supports(DaemonCapability.batchClose.rawValue), !daemon.supports(DaemonCapability.terminalReap.rawValue) else {
            return []
        }
        return workspace.screens.flatMap(\.panes).flatMap(\.tabs).compactMap { tab in
            tab.kind == .pty ? tab.terminalID.map { ($0, tab.terminalIncarnation) } : nil
        }
    }

    /// `reason` `.sessionEnd`: a workspace its creator closes again because its first tab did not start, kept out of Recently
    /// Closed (`close-reason-v1`). `ifEmpty`: only while it has no tab (`close-workspace-if-empty-v1`; else `workspace_not_empty`).
    /// A workspace the daemon no longer has counts as closed (`isAlreadyClosed`).
    ///
    /// `awaitingReplyOn` (opt-in, a person's close: the sidebar batch, Close Workspace from the keys, menu, CLI and MCP,
    /// the palette, the bulk closes): the close ends when the daemon answers it (its reply or refusal) or the connection
    /// ends, never on the client request deadline (2 s then, 30 s since #35075; `DaemonConnection.closeWorkspaceAwaitingReply`).
    /// A busy daemon commits a close it answers late, and a close that gave up first listed the row again as refused and left it out of Undo.
    /// Its safety net is the daemon's bound (`DaemonService.closeReplyBound`, 60 s) for a daemon that keeps its socket
    /// open and never answers: past it that daemon's store decides (``unanswered(_:on:connection:)``), not the timeout.
    /// Nil keeps the control deadline: an internal close (a repair, a half-made create, a lane's close, quit) that must
    /// end on time and shows no row that a late reply could make false.
    ///
    /// - Returns: The workspace revision the daemon's reply names (the store holds the close once it is there,
    ///   ``storeSettled(_:answeredAt:on:connection:)``); nil when no reply says it (already closed, or decided from the store).
    @discardableResult
    public static func close(_ key: WorkspaceKey, terminals: [Terminal], on connection: DaemonConnection, reason: CloseReason? = nil,
                             ifEmpty: Bool = false, awaitingReplyOn daemon: DaemonService? = nil) async throws -> UInt64? {
        let bound = await daemon?.closeReplyBound
        do {
            if await connection.supportsBatchClose {
                if let bound {
                    return try await connection.closeWorkspaceAwaitingReply(key, endTerminals: true, reason: reason, ifEmpty: ifEmpty, within: bound).workspaceRevision
                }
                return try await connection.closeWorkspace(key, endTerminals: true, reason: reason, ifEmpty: ifEmpty).workspaceRevision
            }
            for terminal in terminals { try? await connection.closeTerminal(terminal.id, incarnation: terminal.incarnation) }
            if let bound {
                return try await connection.closeWorkspaceAwaitingReply(key, ifEmpty: ifEmpty, within: bound).workspaceRevision
            }
            return try await connection.closeWorkspace(key, ifEmpty: ifEmpty).workspaceRevision
        } catch where isAlreadyClosed(error) {
            return nil
        } catch DaemonError.timedOut(_) where daemon != nil {
            if let daemon { try await unanswered([key], on: daemon, connection: connection) }
            return nil
        }
    }

    /// A close whose daemon did not answer within its bound, decided from the store as it is now and not from the
    /// timeout. It went through when the store of the same connection lists none of `keys` (a close's events can come
    /// without its reply). Else, or when the connection changed, it throws ``CloseUnanswered``: the result is unknown
    /// (a paused daemon may still close it), the caller lists the rows again with that reason, and a close that commits
    /// later removes them as any close does. It never waits for the store to catch up: that wait can hang on a resync
    /// snapshot only the unanswering daemon sends, and a store that is behind can only turn a done close into this
    /// unknown result, which its late events then settle.
    public static func unanswered(_ keys: [WorkspaceKey], on daemon: DaemonService, connection: DaemonConnection) async throws {
        if await !lists(keys, on: daemon, connection: connection) { return }
        throw CloseUnanswered()
    }

    /// Whether the store lists any of `keys`; true (unknown) when `connection` is no longer the daemon's.
    @MainActor private static func lists(_ keys: [WorkspaceKey], on daemon: DaemonService, connection: DaemonConnection) -> Bool {
        daemon.connection !== connection || daemon.store.workspaces.contains { $0.key.map(keys.contains) ?? false }
    }

    /// What a close's toast says for `failure`: its reason in the person's words (its machine did not answer), else nil
    /// (the generic "could not be closed").
    public static func shownReason(_ failure: ActionWorkFailure?) -> String? { failure?.shownReason }

    /// Whether `error` is the daemon saying the workspace is already gone: closed before this request came
    /// ("unknown workspace ..."), or by another close that committed while this one was on its way ("close
    /// target disappeared"). A close asks for the workspace to be gone, so either is a close that went through,
    /// never a refusal (Leo 2026-10-31, a sidebar close of 8 rows showed "The workspace could not be closed."
    /// above "Closed 8 workspaces": "plus the silly things when it apparently races a delete"). A refusal (for
    /// example `workspace_not_empty`) has a code or another message and still fails.
    public static func isAlreadyClosed(_ error: any Error) -> Bool {
        guard case let DaemonError.command(cmd, message, code, _, _) = error, cmd == CloseWorkspaceRequest.command, code == nil
        else { return false }
        return message.hasPrefix("unknown workspace") || message == "close target disappeared"
    }
}
