public import CmuxNextBridge
public import CmuxNextDaemon
public import CmuxNextLayout

// Persistence: the registry is saved in the daemon's `personal` window
// projection (`WindowStateStore`), one `WindowRecord` per window, together
// with that window's own `WindowState` fields. Rebuilding it from them: `WindowRegistry+SavedRecords`.

/// What a window record reads of the window's own state (the App's `WindowState`), as values.
public struct WindowRecordState: Equatable, Sendable {
    public var workspaceID: String?, machineID: String, activeScreenID: String?, sidebarWidth: Double?, sidebarHidden: Bool
    public var profileID: ProfileID, profileWorkspaces: [ProfileID: String], page: String?, viewSet: WorkspaceViewSet?
    public var chiefPanel: ChiefPanel, docks: WindowDocks, stageWorkspaceID: String?

    public init(workspaceID: String?, machineID: String, activeScreenID: String?, sidebarWidth: Double?, sidebarHidden: Bool, profileID: ProfileID,
                profileWorkspaces: [ProfileID: String], page: String?, viewSet: WorkspaceViewSet?, chiefPanel: ChiefPanel, docks: WindowDocks, stageWorkspaceID: String?) {
        (self.workspaceID, self.machineID, self.activeScreenID, self.sidebarWidth, self.sidebarHidden, self.profileID) = (workspaceID, machineID, activeScreenID, sidebarWidth, sidebarHidden, profileID)
        (self.profileWorkspaces, self.page, self.viewSet, self.chiefPanel, self.docks, self.stageWorkspaceID) = (profileWorkspaces, page, viewSet, chiefPanel, docks, stageWorkspaceID)
    }
}

@MainActor extension WindowRegistry {
    /// The saved record of window `id` (nil for an incognito window), with the window-local fields from
    /// `state` (nil when no state exists yet) and `order` (front = 0).
    /// `selectedTabs` is the remembered tab per pane of its workspaces; `machines` the machine each
    /// workspace was last seen on (`WindowManager.seenMachine`), of which the record keeps those
    /// that are not this Mac (`localMachine`).
    public func record(_ id: String, state: WindowRecordState?, localMachine: String, order: Int, isFullScreen: Bool = false,
                       selectedTabs: [String: String] = [:], machines: [String: String] = [:]) -> WindowRecord? {
        // Incognito windows are never restored: nothing of them is saved.
        // A window that owns nothing is only a view of other windows' workspaces (`openView`): they are saved with their
        // owners, and a record that named one would take it from its owner at the next launch (`init(records:)`).
        guard let window = window(id), !isIncognito(id), !window.ownedIDs.isEmpty else { return nil }
        let selected = state?.workspaceID.flatMap { window.workspaceIDs.contains($0) ? $0 : nil } ?? window.workspaceIDs.first
        var record = WindowRecord(
            id: id,
            workspaceKey: selected.map(WorkspaceKey.init(rawValue:)),
            workspaceKeys: window.ownedIDs.map(WorkspaceKey.init(rawValue:)), // a guest is its owner's to save
            machine: state.flatMap { $0.machineID == localMachine ? nil : $0.machineID },
            screenID: state?.activeScreenID.map(ResourceID.init(rawValue:)),
            frame: window.frame.map(WindowFrame.init(rect:)),
            display: window.display,
            isFullScreen: isFullScreen,
            sidebarWidth: state?.sidebarWidth,
            sidebarHidden: state?.sidebarHidden ?? false,
            selectedTabs: selectedTabs,
            order: order,
            profile: state.flatMap { $0.profileID == .defaultProfile ? nil : $0.profileID },
            profileWorkspaces: Dictionary(
                (state?.profileWorkspaces ?? [:]).compactMap { profile, workspace in
                    window.workspaceIDs.contains(workspace) ? (profile.rawValue, WorkspaceKey(rawValue: workspace)) : nil
                }, uniquingKeysWith: { first, _ in first }),
            page: state?.page,
            isClosed: !window.isOpen
        )
        for workspace in window.workspaceIDs {
            if let machine = machines[workspace], machine != localMachine { record.workspaceMachines[workspace] = machine }
        }
        // The workspaces shown side by side (`sidebar.multiView`), those the window still lists.
        let shown = state?.viewSet?.pruned(keeping: window.workspaceIDs.contains)
        record.multiView = shown.flatMap { $0.ids.count > 1 && $0.contains(selected ?? "") ? $0.record : nil }
        record.chiefPanel = state?.chiefPanel.record
        // The docked workspaces (`window.dockedWorkspaces`), those the window still lists.
        if var docks = state?.docks, LayoutTunables.dockedWorkspaces.value {
            docks.prune(keeping: window.workspaceIDs.contains)
            docks.store(into: &record, stage: state?.stageWorkspaceID.flatMap { window.workspaceIDs.contains($0) ? $0 : nil })
        }
        return record
    }
}
