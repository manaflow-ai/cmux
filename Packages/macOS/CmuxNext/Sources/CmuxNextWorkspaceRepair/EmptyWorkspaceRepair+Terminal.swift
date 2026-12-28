public import CmuxNextDaemon

extension EmptyWorkspaceRepair {
    /// ``fillFirstTab(_:_:)`` with a plain terminal; its surface.
    public func fillFirstTerminal(_ key: WorkspaceKey) async throws -> SurfaceID? {
        try await fillFirstTab(key) { try await create(key) }
    }
}
