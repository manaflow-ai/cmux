import CmuxNextDaemon

/// Each session id's daemons (`DaemonStore.registryID`), read from `daemons` at the first lookup and kept for the
/// index's life. For a pass that resolves many `<session>:<ws_…>` refs (`WorkspaceLayoutRefs`): a sidebar pass built a
/// fresh daemon list and read every machine's `registryID` per ref (field hangs: ~1.8 s over 25 stalls at 88 machines).
/// Make one per pass: an index kept across passes never sees a machine that connects later.
@MainActor
public final class DaemonSessionIndex {
    private let daemons: () -> [DaemonService]
    private var bySession: [String: [DaemonService]]?

    public init(_ daemons: @escaping () -> [DaemonService]) { self.daemons = daemons }

    /// The daemons whose store has session id `session`, in `daemons` order.
    public func daemons(session: String) -> [DaemonService] {
        if let bySession { return bySession[session] ?? [] }
        var map: [String: [DaemonService]] = [:]
        for daemon in daemons() { if let id = daemon.store.registryID { map[id, default: []].append(daemon) } }
        bySession = map
        return map[session] ?? []
    }
}
