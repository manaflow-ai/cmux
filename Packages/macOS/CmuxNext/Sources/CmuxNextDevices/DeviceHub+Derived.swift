import CmuxNextCompat

/// The state ``DeviceHub`` derives from a device-list read, kept so that a read wakes observers only for what changed
/// (RFD 0226: derived state the main thread draws from a cache, invalidated by the change itself).
extension DeviceHub {
    /// Writes everything derived from ``devices`` (``deviceNames``, ``macScreenAvailability``, ``sharesMacScreen``),
    /// each only when it differs: a write wakes its observers, an unchanged value must not.
    func updateDerived() {
        let names = Dictionary(devices.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        if names != deviceNames { deviceNames = names }
        updateMacScreenDerived()
    }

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
    /// permission read that landed meanwhile) is pruned again from its newer list. `read` is the ``listedRead`` of
    /// `listed`: when a newer list landed while the walk ran, this prune is dropped (that list prunes for itself, and
    /// may have put a device back).
    func forgetPermissions(notListedIn listed: [String], run: Int, read: Int) async {
        guard !listed.isEmpty, !permissions.isEmpty else { return }
        let before = permissions
        let changes = await Self.prunedPermissions(before, listed: listed, keeping: identity.id)
        await afterPermissionWalk?()
        guard run == generation, read == listedRead else { return }
        var next = permissions, wrote = false
        // Hosts whose list moved while the walk ran (a permission read landed): pruned again below from the newer list.
        let moved = next.filter { host, list in list != before[host] }
        for (host, kept) in changes where moved[host] == nil && next[host] == before[host] {
            next[host] = kept
            wrote = true
        }
        for (host, kept) in Self.prune(moved, listed: Set(listed), keeping: identity.id) {
            next[host] = kept
            wrote = true
        }
        if wrote { permissions = next }
    }

    /// The hosts whose permission list changes when only `listed` devices remain: nil for a host that left (other
    /// than `keeping`, this device), the kept viewers for a host that lost some. Unchanged hosts are absent.
    @concurrent nonisolated static func prunedPermissions(_ permissions: [String: [HubPermission]], listed: [String],
                                                          keeping: String) async -> [String: [HubPermission]?] {
        prune(permissions, listed: Set(listed), keeping: keeping)
    }

    /// ``prunedPermissions(_:listed:keeping:)`` on the calling thread, for a few hosts.
    nonisolated static func prune(_ permissions: [String: [HubPermission]], listed: Set<String>,
                                  keeping: String) -> [String: [HubPermission]?] {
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

extension HubDevice {
    /// Whether `a` and `b` differ at most in `lastSeenAt`, which nothing derived from the list reads: most device-list
    /// reads change only that.
    static func sameIgnoringLastSeen(_ a: [HubDevice], _ b: [HubDevice]) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).allSatisfy { first, second in
            var first = first
            first.lastSeenAt = second.lastSeenAt
            return first == second
        }
    }
}
