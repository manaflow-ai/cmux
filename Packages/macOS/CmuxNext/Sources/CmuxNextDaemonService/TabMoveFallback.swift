public import CmuxNextDaemon

/// The daemon steps of a tab's move to a new pane on a daemon without `tab-drag-v1`: the split or the column is made
/// first and the tab put in it. Daemon calls only: the app's tab moves show the move and its outcome.
public enum TabMoveFallback {
    /// Split, then put the tab in the new pane. `split {tab}` moves it
    /// atomically where supported; otherwise the spawned terminal is
    /// replaced by the tab. The daemon always inserts the new pane after
    /// `target`, so left and top edges swap the two panes afterwards, but
    /// only when `target` still exists: if moving the tab emptied and closed
    /// it (its last tab), the new pane already sits in its place and a swap
    /// would fail with "unknown pane/target".
    public static func split(_ surface: SurfaceID, target: PaneID, edge: PaneEdge, connection: DaemonConnection) async throws {
        let direction: SplitDirection = edge == .left || edge == .right ? .right : .down
        let created = try await connection.split(target, direction: direction, movingTab: surface)
        let newPane: PaneID
        if created.surface == surface {
            newPane = try await pane(holding: surface, connection: connection)
        } else {
            newPane = try await adopt(surface, into: created, connection: connection)
        }
        guard edge == .left || edge == .top, newPane != target else { return }
        let panes = try await connection.listWorkspaces().workspaces.flatMap(\.screens).flatMap(\.panes)
        guard panes.contains(where: { $0.id == target }) else { return }
        try await connection.swapPane(newPane, with: .pane(target))
    }

    /// The tab to a new column beside `anchor`'s, after `afterColumn` (nil: after the screen's last column), in one
    /// `move-tab-to-column`; a daemon without it makes the column and puts the tab in it.
    public static func column(_ surface: SurfaceID, beside anchor: PaneID, afterColumn: ColumnID?, width: Double, keepFocus: Bool,
                              transaction: ClientTransactionID?, connection: DaemonConnection) async throws {
        do {
            _ = try await connection.moveTabToColumn(surface, target: .pane(anchor), afterColumn: afterColumn,
                                                     width: width, keepFocus: keepFocus, transaction: transaction)
        } catch DaemonError.missingCapabilities {
            let created = try await connection.newColumn(rightOf: anchor, width: width)
            _ = try await adopt(surface, into: created, connection: connection)
        }
    }

    /// Moves `surface` into the pane holding the freshly spawned `created`
    /// tab, then closes the spawned terminal. Returns that pane.
    private static func adopt(_ surface: SurfaceID, into created: SurfaceCreated, connection: DaemonConnection) async throws -> PaneID {
        let pane = try await pane(holding: created.surface, connection: connection)
        _ = try await connection.moveTab(surface, to: pane, index: 0)
        if let terminal = created.terminalID {
            try await connection.closeTerminal(terminal, incarnation: created.terminalIncarnation)
        } else {
            try await connection.closeTab(created.surface)
        }
        return pane
    }

    private static func pane(holding surface: SurfaceID, connection: DaemonConnection) async throws -> PaneID {
        let panes = try await connection.listWorkspaces().workspaces.flatMap(\.screens).flatMap(\.panes)
        guard let pane = panes.first(where: { $0.tabs.contains { $0.surface == surface } }) else {
            throw DaemonError.malformedResponse("pane for surface \(surface) not found")
        }
        return pane.id
    }
}
