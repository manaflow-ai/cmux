import Foundation

/// The full re-read: a reconnect's, beside the socket, and Settings › Devices › Refresh.
extension DeviceHub {
    /// Starts a reconnect's re-read beside the socket (``reconnectRefresh``), replacing one still running.
    func startReconnectRefresh() {
        reconnectRefresh?.cancel()
        let run = generation
        reconnectRefresh = Task { [weak self] in
            await self?.beforeReconnectRefresh?()
            guard let self, run == self.generation, !Task.isCancelled else { return }
            await self.refreshAll()
        } // task-owner: stopSocket cancels it; the next connect replaces it
    }

    /// Everything again (a reconnect, Settings › Devices › Refresh): pushes have no
    /// backlog, so nothing read before is trusted. That includes this device's access
    /// to every other device, read from each host's permission list.
    public func refreshAll() async {
        await refreshMe()
        await refreshDevices()
        for host in permissionHosts {
            // A newer connect (or a stop) replaced this re-read: the rest of the walk is its work now.
            if Task.isCancelled { return }
            await refreshPermissions(host: host)
        }
        await refreshRelays()
        await refreshSettings()
    }

    /// The hosts whose permission lists a refresh reads: this device's own, then every
    /// other listed device that shares Mac Screen or whose list was read before.
    var permissionHosts: [String] {
        [identity.id] + devices.filter { $0.id != identity.id && ($0.macScreenShared || permissions[$0.id] != nil) }.map(\.id)
    }
}
