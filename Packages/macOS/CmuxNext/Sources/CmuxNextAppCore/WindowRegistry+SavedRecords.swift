public import CmuxNextDaemon
public import CmuxNextLayout
public import CoreGraphics

// Persistence: the registry is saved in the daemon's `personal` window
// projection (`WindowStateStore`), one `WindowRecord` per window, together
// with that window's own `WindowState` fields (the App's `WindowRegistry+Records`).

@MainActor extension WindowRegistry {
    /// Rebuilds membership from saved records, front window first. A
    /// workspace listed by two records (older builds let every window show
    /// any workspace) stays with the frontmost; records left with nothing
    /// are dropped (a window exists only while it holds a workspace), so an
    /// empty record from an older build or another client never shows.
    public init(records: [WindowRecord]) {
        self.init()
        let ordered = records.sorted { $0.order < $1.order }
        var owned = Set<String>()
        for record in ordered {
            var ids = record.workspaceKeys.map(\.rawValue)
            if ids.isEmpty, let shown = record.workspaceKey?.rawValue { ids = [shown] }
            ids = ids.filter { owned.insert($0).inserted }
            guard !ids.isEmpty else { continue }
            appendRestored(Window(id: record.id, workspaceIDs: ids, frame: record.frame?.rect, display: record.display))
            // A window the user closed stays closed, with its workspaces (Cmd-Shift-T reopens it).
            if record.isClosed { setRestored(record.id, open: false) }
        }
        // Front window most recent. With every window closed, none opens (#31514: `WindowManager.restore`).
        for window in windows.reversed() { activate(window.id) }
    }

    private mutating func appendRestored(_ window: Window) {
        openWindow(id: window.id, workspaceIDs: window.workspaceIDs, frame: window.frame, display: window.display)
    }
}

extension WindowFrame {
    public init(rect: CGRect) {
        self.init(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
    }

    public var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

// MARK: Docked workspaces (plans/cmux-next/docked-workspace-DESIGN.md)

public extension WindowDocks {
    /// The docks a saved window had; unknown edges are skipped and extents clamped.
    init(record: WindowRecord) {
        self.init()
        if record.dockOrientation == "rowMajor" { orientation = .rowMajor }
        for saved in record.docks ?? [] {
            guard let edge = DockEdge(rawValue: saved.edge) else { continue }
            dock(saved.workspaceKey.rawValue, at: edge, mode: saved.mode == "floating" ? .overlay : .docked,
                 extentPermille: saved.extentPermille, isSidebarPanel: saved.isSidebarPanel)
            if saved.hidden { _ = toggle(edge) }
            if saved.hidesTabBar { setHidesTabBar(true, of: saved.workspaceKey.rawValue) }
        }
    }

    /// Writes the docks, orientation and stage into `record`; no docks write no field.
    func store(into record: inout WindowRecord, stage: String?) {
        guard !all.isEmpty else {
            record.docks = nil
            record.dockOrientation = nil
            record.stageKey = nil
            return
        }
        record.docks = all.map {
            WindowDockRecord(edge: $0.edge.rawValue, workspaceKey: WorkspaceKey(rawValue: $0.workspace),
                             mode: $0.mode == .overlay ? "floating" : "docked", extentPermille: $0.extentPermille, hidden: $0.hidden,
                             hidesTabBar: $0.hidesTabBar, isSidebarPanel: $0.isSidebarPanel)
        }
        record.dockOrientation = orientation == .columnMajor ? nil : orientation.rawValue
        record.stageKey = stage.map(WorkspaceKey.init(rawValue:))
    }
}
