import CmuxNextCompat
public import CmuxNextDaemon

/// Follows daemons' new notifications for the app's notification center (cmux#66086). This Mac's daemon
/// and each Cloud machine's: a Cloud chat's "finished" or "needs input" notice (the VM daemon's
/// `agent_chat_notices`) and its `cmux notify` land in that machine's store, and the person hears
/// them as a local chat's (banner, sound, Dock), where before only this Mac's store was followed.
public final class DaemonNotificationFollowers {
    private var followers: [ObjectIdentifier: Task<Void, Never>] = [:]

    public init() {}

    /// The daemons followed now.
    public var count: Int { followers.count }

    /// Follows each of `daemons` not followed yet and stops following those no longer listed.
    public func sync(_ daemons: [DaemonService], arrived: @escaping @MainActor (DaemonNotification, DaemonService) -> Void) {
        let listed = Set(daemons.map(ObjectIdentifier.init))
        for (id, task) in followers where !listed.contains(id) {
            task.cancel()
            followers[id] = nil
        }
        for daemon in daemons where followers[ObjectIdentifier(daemon)] == nil {
            followers[ObjectIdentifier(daemon)] = Self.follow(daemon.store) { arrived($0, daemon) }
        }
    }

    /// Calls `arrived` once for each notification `store` gets from now on, oldest first. A store's list
    /// holds only the live events of its connection (`DaemonStore+Events`), so the ones already in it
    /// were heard, or came before this follow, and never banner again.
    public static func follow(_ store: DaemonStore, arrived: @escaping @MainActor (DaemonNotification) -> Void) -> Task<Void, Never> {
        let start = store.notifications.map(\.notification.rawValue).max() ?? 0
        return Task {
            var seen = start
            for await newest in ObservationStream({ store.notifications.last?.notification.rawValue ?? 0 }) where newest > seen {
                let fresh = store.notifications.filter { $0.notification.rawValue > seen }
                seen = newest
                for notification in fresh { arrived(notification) }
            }
        }
    }
}
