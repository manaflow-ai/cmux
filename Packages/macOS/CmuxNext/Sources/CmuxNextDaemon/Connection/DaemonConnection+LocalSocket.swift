extension DaemonConnection {
    /// The socket this connection currently uses for a direct local daemon.
    public var readyLocalSocketPath: String? {
        guard isReady, let endpoint, endpoint.isByteClean else { return nil }
        return endpoint.socketPath
    }
}
