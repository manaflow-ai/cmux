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
    /// main thread in this loop for most of each device-list push.
    ///
    /// `read` is the list read this prune belongs to (``DeviceHub/listReadApplied``): a newer list written while the
    /// walk ran may list a device again, so the stale prune is dropped and the newer read prunes instead. A host whose
    /// list changed while the walk ran (a permission read that landed meanwhile) is pruned again from its newer list
    /// on the main actor, so a viewer that left is not kept by it.
    func forgetPermissions(notListedIn listed: [String], run: Int, read: UInt64) async {
        guard !listed.isEmpty, !permissions.isEmpty else { return }
        let before = permissions
        let changes = await Self.prunedPermissions(before, listed: listed, keeping: identity.id)
        guard run == generation, read == listReadApplied else { return }
        if let next = Self.applyingPrune(changes, walked: before, to: permissions, listed: listed, keeping: identity.id) {
            permissions = next
        }
    }

    /// `current` with the walk's `changes` applied, or nil when nothing changes. The walk saw `walked`; a host whose
    /// list moved since (a permission read that landed during the walk) is pruned again from its newer list, so a
    /// viewer that left is not kept by it. Array == is a buffer-identity check for untouched lists, so finding the
    /// moved hosts compares no elements.
    static func applyingPrune(_ changes: [String: [HubPermission]?], walked: [String: [HubPermission]],
                              to current: [String: [HubPermission]], listed: [String],
                              keeping: String) -> [String: [HubPermission]]? {
        var next = current, wrote = false
        var listedSet: Set<String>?
        let moved = current.compactMap { host, list in walked[host] == list ? nil : host }
        for host in Set(changes.keys).union(moved) {
            guard let list = current[host] else { continue }
            if walked[host] == list, let kept = changes[host] {
                next[host] = kept
                wrote = true
                continue
            }
            let listed = listedSet ?? Set(listed)
            listedSet = listed
            if host != keeping, !listed.contains(host) {
                next[host] = nil
                wrote = true
            } else if list.contains(where: { !listed.contains($0.viewerId) }) {
                next[host] = list.filter { listed.contains($0.viewerId) }
                wrote = true
            }
        }
        return wrote ? next : nil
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
