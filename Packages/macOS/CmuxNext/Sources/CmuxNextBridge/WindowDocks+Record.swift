public import CmuxNextDaemon
public import CmuxNextLayout

// MARK: Docked workspaces (plans/cmux-next/docked-workspace-DESIGN.md)

extension WindowDocks {
    /// The docks a saved window had; unknown edges are skipped and extents clamped.
    public init(record: WindowRecord) {
        self.init()
        if record.dockOrientation == "rowMajor" { orientation = .rowMajor }
        for saved in record.docks ?? [] {
            guard let edge = DockEdge(rawValue: saved.edge) else { continue }
            dock(saved.workspaceKey.rawValue, at: edge, mode: saved.mode == "floating" ? .overlay : .docked,
                 extentPermille: saved.extentPermille)
            if saved.hidden { _ = toggle(edge) }
            if saved.hidesTabBar { setHidesTabBar(true, of: saved.workspaceKey.rawValue) }
        }
    }

    /// Writes the docks, orientation and stage into `record`; no docks write no field.
    public func store(into record: inout WindowRecord, stage: String?) {
        guard !all.isEmpty else {
            record.docks = nil
            record.dockOrientation = nil
            record.stageKey = nil
            return
        }
        record.docks = all.map {
            WindowDockRecord(edge: $0.edge.rawValue, workspaceKey: WorkspaceKey(rawValue: $0.workspace),
                             mode: $0.mode == .overlay ? "floating" : "docked", extentPermille: $0.extentPermille, hidden: $0.hidden,
                             hidesTabBar: $0.hidesTabBar)
        }
        record.dockOrientation = orientation == .columnMajor ? nil : orientation.rawValue
        record.stageKey = stage.map(WorkspaceKey.init(rawValue:))
    }
}
