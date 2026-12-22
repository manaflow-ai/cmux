import CmuxRemoteLayerWire

/// Opening a pane with the tab it is and what it saved (PROTOCOL.md, "Instances and storage").
extension RemoteLayerHelperRuntime {
    /// The helper is up. One that takes storage gets what its tabs share now, before any pane.
    func startStorage(_ ready: RemoteLayerMessage.Ready) {
        for surface in surfaces.values { surface.opened = false }
        guard ready.storage == true, let runStorage else { return }
        runStorage.legacy = ready.version == 1
        runStorage.openShared()
    }

    /// Sends `surface.open`, with the tab's id, link and saved values for a helper that takes them: that one waits for
    /// both. Any other helper's pane opens at once, as it did before storage. A version 1 helper, whose pane needs no
    /// opening, is told in a `storage` message.
    func openSurface(_ surface: SurfaceChannel) -> Bool {
        guard let channel, let open = surface.open, let ready else { return true }
        guard ready.storage == true, let runStorage else {
            surface.opened = true
            return ready.version != 2 || channel.send(.surfaceOpen(open))
        }
        runStorage.open(surface.id, identity: surface.identity) { [weak self, weak surface] tab, contents in
            guard let self, let surface, self.runStorage === runStorage, surfaces[surface.id] === surface, !surface.opened,
                  var open = surface.open else { return }
            surface.opened = true
            let link = tab.flatMap { self.owner?.tabLink($0) ?? "cmux://tab/\($0)" }
            guard ready.version == 2 else {
                _ = channel.send(.storage(.init(scope: .instance, contents: contents, instance: tab, link: link)))
                return
            }
            (open.instance, open.link, open.storage) = (tab, link, contents)
            _ = channel.send(.surfaceOpen(open))
            let waiting = pending.filter { $0.0 == surface.id }
            pending.removeAll { $0.0 == surface.id }
            for (id, message) in waiting { _ = send(id, message) }
        }
        return true
    }

    /// Whether surface `id` waits for what it saved: the helper does not know it yet.
    func waitsForStorage(_ id: String) -> Bool {
        ready?.version == 2 && ready?.storage == true && runStorage != nil && surfaces[id]?.opened == false
    }
}

extension RemoteLayerMessage {
    /// Not about the helper's process, so its surface must be open first.
    var isForOpenSurface: Bool {
        if case .access = self { return false }
        return true
    }
}
