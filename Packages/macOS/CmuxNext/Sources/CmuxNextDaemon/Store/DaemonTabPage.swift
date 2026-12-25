/// A page that wants to know which of the daemon's tabs each of its tabs is.
@MainActor
public protocol DaemonTabPage: AnyObject {
    /// `key` is the daemon's tab `id` in `store` (a stand-in's until the daemon made it); said again when it changes.
    func tab(_ key: String, is id: String, in store: DaemonStore)
}
