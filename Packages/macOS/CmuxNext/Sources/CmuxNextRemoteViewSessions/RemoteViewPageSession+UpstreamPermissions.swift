import CmuxNextRemoteView

extension RemoteViewPageSession {
    /// Supplies the app-owned permission policy for explicit upstream share actions.
    /// The default pane policy remains the system prompt for standalone/test sessions.
    public func useUpstreamPermissions(_ permissions: any RemoteUpstreamPermissions) {
        pane.upstreamPermissions = permissions
    }
}
