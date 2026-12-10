public import CmuxNextActions
public import CmuxNextDaemon
public import CmuxNextDaemonService
import CmuxNextSidebar

/// When a person's close may list its row again: by the store's own state, never by the reply alone.
///
/// The daemon writes a command's reply and that command's events from different threads, in no fixed order. A close
/// whose hide (`ClosingWorkspaces`) was lifted at the reply, with its `workspace-closed` event still on its way, drew
/// the closed row again for a few frames, unselected, and then took it away. The reply names the workspace revision
/// of the close's commit; the store holds the close once its own revision is there.
extension WorkspaceClose {
    /// The revision a close's reply named, carried out of the command's body (it runs on the connection).
    public actor Answer {
        /// The reply's workspace revision; nil while no reply said one.
        public private(set) var revision: UInt64?

        public init() {}

        /// Keeps the reply's revision.
        public func keep(_ revision: UInt64?) { self.revision = revision }
    }

    /// Waits until the store holds the close of `key` that the daemon answered at `revision` on `connection`, and says
    /// whether it closed. The wait ends when the store no longer lists the workspace (it closed), when the store's
    /// workspace revision reached the reply's (the store holds the close's commit), when the connection is no longer
    /// the daemon's, or at the daemon's close bound. False only when the store reached the reply's revision on the same
    /// connection and still lists the workspace: the daemon answered a close that did not close it, and its row is
    /// listed again as a refused one. Any other end is true (closed, or unknown: a later close event removes the row).
    ///
    /// With no revision (already closed, decided from the store, an older reply) it returns at once.
    ///
    /// - Parameters:
    ///   - key: The workspace closed.
    ///   - revision: ``Answer/revision`` of the close's reply.
    ///   - daemon: The workspace's machine.
    ///   - connection: The connection that answered the close.
    /// - Returns: Whether the close may count as done.
    @MainActor
    public static func storeSettled(_ key: WorkspaceKey, answeredAt revision: UInt64?, on daemon: DaemonService,
                                    connection: DaemonConnection?) async -> Bool {
        guard let revision, let connection else { return true }
        let store = daemon.store
        let settled: @MainActor () -> Bool = {
            daemon.connection !== connection || store.workspaceRevision >= revision || store.workspace(key: key) == nil
        }
        _ = await LayoutSizingCoordinator.waitUntil(timeout: daemon.closeReplyBound, owner: "WorkspaceClose.storeSettled", settled)
        return daemon.connection !== connection || store.workspaceRevision < revision || store.workspace(key: key) == nil
    }

    /// A person's close of `key` on `daemon` (`waits`: until that machine connects, while `present`), ended once the store
    /// holds it: after the reply, the store applied the events read by then (``DaemonService/appliedThroughReply(on:after:)``)
    /// and ``storeSettled(_:answeredAt:on:connection:)`` held. A close answered and not done fails with ``answeredNotClosed``.
    ///
    /// - Returns: The close's failure; nil when it closed.
    @MainActor
    public static func personsClose(_ key: WorkspaceKey, terminals: [Terminal], on daemon: DaemonService, waits: Bool,
                                    while present: @escaping @MainActor @Sendable () -> Bool) async -> ActionWorkFailure? {
        let answer = Answer()
        let failure = await daemon.failureOnceConnected("close-workspace", waits: waits, while: present) { connection in
            try await ClosingWorkspaces.shared.refusal()
            let revision = try await close(key, terminals: terminals, on: connection, awaitingReplyOn: daemon)
            await answer.keep(revision)
        }
        guard failure == nil else { return failure }
        let connection = daemon.connection
        if let connection { await daemon.appliedThroughReply(on: connection, after: "close workspace") }
        return await storeSettled(key, answeredAt: await answer.revision, on: daemon, connection: connection) ? nil : answeredNotClosed
    }

    /// The failure of a close the daemon answered and the store shows did not happen (``storeSettled(_:answeredAt:on:connection:)``
    /// false): its row is listed again, with the refusal's toast.
    public static var answeredNotClosed: ActionWorkFailure { ActionWorkFailure("close-workspace answered, the workspace is still listed") }
}
