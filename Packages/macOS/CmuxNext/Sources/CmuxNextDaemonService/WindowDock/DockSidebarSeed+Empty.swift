public import CmuxNextDaemon

extension DockSidebarSeed {
    /// Makes the right dock with no tab, the empty Dock page's workspace (Austin 2026-12-10: "the screen default is
    /// nothing there"): workspace `key` on `daemon`, named Dock, pinned to `room` in `home` (this Mac's session) before
    /// its create so it is born in its window's room. `EmptyWorkspaceRepair.keepsEmpty` then leaves it empty.
    @MainActor public static func createEmpty(_ key: WorkspaceKey, on daemon: DaemonService, home: DaemonService, room: ProfileID) async throws {
        guard let connection = daemon.connection else { throw DaemonError.notConnected }
        home.expectPinBeforeCreate(session: daemon.store.registryID, key: key, room: room)
        _ = try await home.connection?.pinWorkspaceBeforeCreate(session: daemon.store.registryID, key: key, to: home.store.profile(room)?.id)
        // Kind `dock`: the phone, the CLI and Cloud list no Dock as a workspace (cmux iOS showed a "Dock" row).
        _ = try await connection.createWorkspaceWaitingForReply(name: RefusalStrings.dockWorkspaceName, key: key, dock: true)
    }
}
