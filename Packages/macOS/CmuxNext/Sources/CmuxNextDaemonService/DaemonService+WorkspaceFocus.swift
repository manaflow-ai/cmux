public import CmuxNextDaemon

extension DaemonService {
    /// Keeps a classic Home selection in the daemon's public focus model.
    /// Older daemons simply have no state-resource focus endpoint.
    public func focusWorkspace(_ resource: ResourceID?) {
        guard let resource, store.servesStateResources else { return }
        send("focus-home-workspace") { connection in
            try await connection.state.focusWorkspace(resource)
        }
    }
}
