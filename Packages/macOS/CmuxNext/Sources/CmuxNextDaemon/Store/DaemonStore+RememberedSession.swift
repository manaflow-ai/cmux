extension DaemonStore {
    /// The session a saved record says this daemon serves, until the daemon names it itself.
    public func rememberSession(_ id: String) {
        if registryID == nil { registryID = id }
    }
}
