/// The session a saved record says a daemon serves, until the daemon names it itself.
@MainActor public struct RememberedSession {
    let id: String

    public init(_ id: String) { self.id = id }

    public func restore(in store: DaemonStore) {
        if store.registryID == nil { store.registryID = id }
    }
}
