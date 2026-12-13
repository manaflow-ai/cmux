public import CmuxNextActions
import CmuxNextCompat
public import CmuxNextDaemon
public import CmuxNextLayout
import CmuxNextWakeups

/// Domain helpers for atomic split/close sizing policies, `layout_revision` fencing lookups,
/// capability sync, and tracked tab-group closes (`CMUX-2278` / `CMUX-2281`).
@MainActor
public struct LayoutSizingCoordinator {
    public init() {}
    public static func splitPolicy(daemon: DaemonService, layoutModel: LayoutModel?) -> SplitSizingPolicy? {
        guard daemon.supports(DaemonCapability.splitSizingPolicy.rawValue) else { return nil }
        let isEven = layoutModel.map { $0.splitSizing == .even } ?? LayoutSizingBatch.defaultSplitSizingEven
        return isEven ? .even : .halve
    }

    public static func closePolicy(daemon: DaemonService, layoutModel: LayoutModel?) -> CloseSizingPolicy? {
        guard daemon.supports(DaemonCapability.closeSizingPolicy.rawValue) else { return nil }
        let even = layoutModel.map { $0.splitSizing == .even } ?? LayoutSizingBatch.defaultSplitSizingEven
        let fitColumns = layoutModel.map { $0.newColumnWidthMode == .fitScreen } ?? LayoutSizingBatch.defaultFitColumns
        return CloseSizingPolicy(even: even, fitColumns: fitColumns)
    }

    public static func agentSplitSizing(split: SplitDirection?, around: CmuxNextDaemon.SplitID?,
                                        sizing: SplitSizingPolicy?, daemon: DaemonService) -> SplitSizingPolicy? {
        guard split != nil, around == nil, daemon.supports(DaemonCapability.splitSizingPolicy.rawValue) else { return nil }
        return sizing ?? (LayoutSizingBatch.defaultSplitSizingEven ? .even : .halve)
    }

    /// Non-reaping daemons close PTY tabs via `close-terminal` (which does not carry `close_sizing`),
    /// so client-side fenced close equalization stays active unless both capabilities are advertised.
    public static func supportsAtomicCloseSizing(_ supports: (String) -> Bool) -> Bool {
        supports(DaemonCapability.closeSizingPolicy.rawValue)
            && supports(DaemonCapability.terminalReaperActive.rawValue)
    }

    public static func syncCapabilities(on model: LayoutModel, daemon: DaemonService, edgeDocks: Bool, rows: Bool) {
        if model.acceptsEdgeDockDrops != edgeDocks { model.acceptsEdgeDockDrops = edgeDocks }
        if model.acceptsRowOps != rows { model.acceptsRowOps = rows }
        let atomicClose = supportsAtomicCloseSizing(daemon.supports)
        if model.atomicCloseSizing != atomicClose { model.atomicCloseSizing = atomicClose }
    }

    public static func holdSplitSizing(daemon: DaemonService, layout: LayoutModel?, pane: CmuxNextLayout.PaneID?,
                                       direction: SplitDirection) -> (@MainActor (Bool) -> Void)? {
        guard !daemon.supports(DaemonCapability.splitSizingPolicy.rawValue), let layout, let pane else { return nil }
        return layout.showSplitSizing(splitting: pane, axis: direction == .right ? .horizontal : .vertical)
            .map { shown -> @MainActor (Bool) -> Void in { [weak layout] landed in layout?.settleSplitSizing(shown, landed: landed) } }
    }

    public static func layoutRevision(for values: [LayoutIntent.SizeValue], in layoutModel: LayoutModel,
                                      screens: [CmuxNextLayout.ScreenID: CmuxNextDaemon.ScreenID],
                                      workspace: WorkspaceModel) -> UInt64? {
        guard let first = values.first else { return nil }
        let screenID: CmuxNextLayout.ScreenID? = switch first {
        case .ratio(let split, _): layoutModel.screens.first { $0.layout.ratio(of: split) != nil }?.id
        case .width(let column, _, _): layoutModel.screens.first { $0.layout.columns.contains { $0.id == column } }?.id
        }
        return screenID.flatMap { screens[$0] }.flatMap { handle in workspace.screens.first { $0.handle == handle }?.layoutRevision }
    }

    public static func layoutRevision(forColumn column: CmuxNextLayout.ColumnID, in layoutModel: LayoutModel,
                                      screens: [CmuxNextLayout.ScreenID: CmuxNextDaemon.ScreenID],
                                      workspace: WorkspaceModel) -> UInt64? {
        let screenID = layoutModel.screens.first { $0.layout.columns.contains { $0.id == column } }?.id
        return screenID.flatMap { screens[$0] }.flatMap { handle in workspace.screens.first { $0.handle == handle }?.layoutRevision }
    }

    public static func atomicSplitPlan(pane: CmuxNextLayout.PaneID, axis: SplitAxis, daemon: DaemonService,
                                       layoutModel: LayoutModel) -> (policy: SplitSizingPolicy?, legacy: [SplitRatioChange]) {
        if let policy = splitPolicy(daemon: daemon, layoutModel: layoutModel) { return (policy, []) }
        return (nil, layoutModel.splitSizingChanges(splitting: pane, axis: axis))
    }

    public static func closeTabGroup(_ group: CmuxNextDaemon.TabGroupID, on daemon: DaemonService,
                                     closeSizing: CloseSizingPolicy?, coordinator: ReopenCoordinator,
                                     registry: ActionRegistry, onFailure: @escaping @MainActor () -> Void) {
        let work = coordinator.runTrackedClose(on: daemon, label: "close-tab-group") { c in
            _ = try await c.closeTabGroup(group, closeSizing: closeSizing)
        }
        registry.track(Task {
            let failure = await work.value
            if failure != nil { onFailure() }
            return failure
        })
    }

    public static func sendRowHeights(column: CmuxNextLayout.ColumnID, handle: CmuxNextDaemon.ColumnID,
                                      values: [RowHeightValue], fit: Bool, expectedRevision: UInt64?,
                                      daemon: DaemonService, onRejected: @escaping @MainActor () -> Void) {
        let wire = RowCommands.makeTransaction()
        Task {
            let ok = await daemon.intend("set-row-heights", .setRowHeights(column: handle, heights: values),
                                         transaction: ClientTransactionID(rawValue: String(wire))) { connection in
                try await RowCommands(connection).setRowHeights(column: handle, heights: values, fit: fit, transaction: wire,
                                                                expectedLayoutRevision: expectedRevision)
            } != nil
            if !ok { onRejected() }
        }
    }

    /// Bounded observation wait (`DemandTimer`-backed) so callers chained on `pendingCreate`
    /// never hang indefinitely if a target tab never appears or the workspace closes.
    public static func waitUntil(timeout: Duration, owner: String, _ holds: @escaping @MainActor () -> Bool) async -> Bool {
        if holds() || Task.isCancelled { return holds() }
        // main-hop-allow: bounded ObservationStream read of `holds` per change, cancelled at `timeout`.
        let found = Task { @MainActor () -> Bool in
            for await now in ObservationStream({ holds() }) where now || Task.isCancelled { return now }
            return false
        }
        let bound = DemandTimer(owner: owner)
        bound.schedule(after: timeout) { @MainActor in found.cancel() }
        defer { bound.cancel() }
        return await withTaskCancellationHandler { await found.value } onCancel: { found.cancel() }
    }
}
