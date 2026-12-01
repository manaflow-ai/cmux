import CmuxNextCompat

/// The state ``DeviceHub`` derives from a device-list read, kept so that a read wakes observers only for what changed
/// (RFD 0226: derived state the main thread draws from a cache, invalidated by the change itself).
extension DeviceHub {
    /// Writes ``macScreenAvailability`` and ``sharesMacScreen`` from ``devices`` when they differ: a write wakes their
    /// observers, an unchanged value must not.
    func updateMacScreenDerived() {
        let availability = HubDevice.macScreenAvailability(in: devices)
        if availability != macScreenAvailability { macScreenAvailability = availability }
        let shares = thisDevice?.macScreenShared ?? false
        if shares != sharesMacScreen { sharesMacScreen = shares }
    }

    /// A device that left the list takes its permissions along, as host and as viewer.
    ///
    /// The walk over every host's viewers runs off the main actor (``prunedPermissions(_:listed:keeping:)``), and the
    /// main actor writes `permissions` once, only when something left. Before, it wrote each changed host in place
    /// while iterating: every write copied the whole dictionary and woke its observers, and a fleet of hosts kept the
    /// main thread in this loop for most of each device-list push. A host whose list changed while the walk ran (a
    /// permission read that landed meanwhile) keeps the newer list.
    func forgetPermissions(notListedIn listed: [String], run: Int) async {
        guard !listed.isEmpty, !permissions.isEmpty else { return }
        let before = permissions
        let changes = await Self.prunedPermissions(before, listed: listed, keeping: identity.id)
        guard run == generation, !changes.isEmpty else { return }
        var next = permissions, wrote = false
        for (host, kept) in changes {
            // A host whose list moved while the walk ran is left as it is now: the newer read wins.
            guard next[host] == before[host] else { continue }
            next[host] = kept
            wrote = true
        }
        if wrote { permissions = next }
    }

    /// The hosts whose permission list changes when only `listed` devices remain: nil for a host that left (other
    /// than `keeping`, this device), the kept viewers for a host that lost some. Unchanged hosts are absent.
    @concurrent nonisolated static func prunedPermissions(_ permissions: [String: [HubPermission]], listed: [String],
                                                          keeping: String) async -> [String: [HubPermission]?] {
        let listed = Set(listed)
        var changes: [String: [HubPermission]?] = [:]
        for (host, list) in permissions {
            if host != keeping, !listed.contains(host) {
                changes[host] = .some(nil)
                continue
            }
            guard list.contains(where: { !listed.contains($0.viewerId) }) else { continue }
            changes[host] = .some(list.filter { listed.contains($0.viewerId) })
        }
        return changes
    }

    /// Drops every permission that names `id`, as host and as viewer, in one write: each in-place write copied the
    /// dictionary and woke its observers.
    func forgetPermissions(of id: String) {
        let current = permissions
        var next = current, wrote = current[id] != nil
        next[id] = nil
        for (host, list) in current where list.contains(where: { $0.viewerId == id }) {
            next[host] = list.filter { $0.viewerId != id }
            wrote = true
        }
        if wrote { permissions = next }
    }
}
