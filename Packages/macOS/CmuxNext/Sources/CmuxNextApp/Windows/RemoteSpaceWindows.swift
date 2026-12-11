import CmuxNextCompat
import CmuxNextDaemon
import Foundation

/// The window side of a Remote Space (``RemoteSpaceCoordinator``): shows the space once its computer
/// connects, and drops the empty local workspace the Create a Space page made before the person
/// picked a remote computer.
@MainActor
struct RemoteSpaceWindows {
    /// Made for one call and dropped (``RemoteSpaceWiring``'s coordinator host), so it holds the manager strongly.
    let windows: WindowManager

    /// Brings a Remote Space online once its computer connects and its binding is saved: the window showing
    /// `space` takes the space's workspaces no other window showing it holds (never another space's), selects
    /// one on that computer, or makes the first one on `daemon`. `makesWorkspace` false: a Cmd-N that waited for the
    /// host makes and selects the workspace itself, so this only takes the workspaces (one Cmd-N, one workspace).
    /// `selects` false: a re-check once the window's first workspace on its way failed, which never moves the selection.
    func showReady(space: ProfileID, daemon: DaemonService, preferredWindowID: String?, makesWorkspace: Bool, selects: Bool = true) {
        let windowState = preferredWindowID.flatMap { windows.states[$0] }.flatMap { $0.profileID == space ? $0 : nil } ?? windows.states.values.first { $0.profileID == space }
        guard let windowState else { return }
        let adoptable = windows.adoptableWorkspaces(in: space, for: windowState.id)
        if !adoptable.isEmpty { windows.transition { $0.move(adoptable, to: windowState.id) } }
        guard makesWorkspace else { return }
        let visible = WindowProfiles.visible(windows.registry.members(of: windowState.id), profile: space, machines: windows.services.machines)
        if let pick = visible.first(where: { daemon.store.workspace(id: $0) != nil }) { if selects { windows.select(pick, in: windowState) }; return }
        let first = windows.services.remoteSpaces.coordinator.firstWorkspaces, id = windowState.id // one on its way here: if it fails and the window still shows the Space, look again
        if first.ifFailed(of: space, window: id, then: { if windows.states[id]?.profileID == space { showReady(space: space, daemon: daemon, preferredWindowID: id, makesWorkspace: true, selects: false) } }) { return }
        first.start(space: space, windowID: windowState.id, on: daemon, reason: "host ready") { key in var spawn = WorkspaceSpawn(profile: space, newTabPage: false); spawn.key = key; return windows.startWorkspace(spawn, on: daemon, into: windowState.id) }
    }

    /// Whether a launch leaves `workspaceID` unrevealed: the window `WindowManager.reveal(workspaceID:)` would show it in
    /// keeps to its SSH host's Space (D3, ``RemoteSpaceCoordinator/keepsWindows(in:)``). It stays in its own Space's sidebar.
    func revealWaitsForHost(_ workspaceID: String) -> Bool {
        let target = windows.actingWindow(for: workspaceID).flatMap { windows.registry.value.window($0)?.isOpen == true ? windows.controller(for: $0)?.state : nil } ?? windows.active?.state
        return target.map { landingWaitsForHost(in: $0) } ?? false
    }

    /// Whether the relaunch's landing leaves `state`'s window as restored: it keeps to its SSH host's Space (D3) and that
    /// Space does not show `workspaceID` (nil: This Mac's Home or first workspace, which it never shows).
    func landingWaitsForHost(in state: WindowState, showing workspaceID: String? = nil) -> Bool {
        guard windows.services.remoteSpaces.coordinator.keepsWindows(in: state.profileID) else { return false }
        return workspaceID.map { WindowProfiles.visible([$0], profile: state.profileID, machines: windows.services.machines).isEmpty } ?? true
    }

    /// Closes an untouched provisional local workspace created while the Create a Space page was open,
    /// after the person bound that space to a remote computer. One still on its way (Create pressed while its create ran: only its claim
    /// exists, made quiet at Create) closes once listed; the wait ends then, or at the next change of This Mac's list once its create failed.
    func closeTemporaryLocalWorkspace(_ id: String) {
        let windows = windows, local = windows.services.machines.local
        if windows.services.machines.workspace(id: id) == nil, windows.claims.pending[id] != nil {
            windows.claims.quiet.insert(id)
            Task { for await count in ObservationStream({ local.store.workspace(id: id) != nil ? -1 : local.store.workspaces.count }) { // task-owner: ends when the page is listed (-1) or its claim is gone
                if count < 0 { return RemoteSpaceWindows(windows: windows).closeTemporaryLocalWorkspace(id) }; if windows.claims.pending[id] == nil { return } } }; return
        }
        guard let (workspace, daemon) = windows.services.machines.workspace(id: id), daemon.isLocal, let key = workspace.key else { return }
        let tabs = workspace.allTabs
        guard tabs.count <= 1, tabs.allSatisfy({ windows.services.agentTabs.isNewTabPage($0.id) }) else { return }
        daemon.send("close-workspace") { connection in
            try await WorkspaceClose.close(key, terminals: [], on: connection)
        }
    }
}
