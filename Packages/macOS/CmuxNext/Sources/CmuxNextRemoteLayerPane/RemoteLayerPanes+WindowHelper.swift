import Foundation

/// A full-window helper starts with cmux: its tab comes back with its workspace, and the helper starts without a
/// click. Every other restored helper tab still waits for the person (``RemoteLayerPaneSession/Phase/paused``).
extension RemoteLayerPanes {
    /// Tab `key` fills a window: a helper of it that waits for the person since a relaunch or a reopen starts now, when
    /// ``startsItself(_:)`` allows it. A tab whose session is not made yet starts as that is made, so its pane never
    /// shows Start first.
    public func startItself(_ key: String) {
        if let session = sessions[key] { return session.startItself(self) }
        startsWhenMade(key)
    }

    /// Whether cmux may start `source` with no click, though a route from the store names it.
    ///
    /// SECURITY: the click a restored tab waits for keeps a stored route from starting a program the person did not
    /// choose. Without it the code itself must be the person's choice, whole: cmux's own code, or a helper they added
    /// whose code on disk is the build they added and is sealed (``RemoteLayerCode/sealed``), the rule a helper that
    /// opens at launch keeps (``startBackground(_:)``). A changed build waits for Start and then runs in Preview, a helper
    /// that is not sealed asks for its start, and one not added is refused, all as today. A helper reached by its socket
    /// is another program's to start. The start itself checks the code again.
    @concurrent nonisolated func startsItself(_ source: RemoteLayerHelperSource) async -> Bool {
        guard case .launch(let path, _) = source else { return false }
        let check = await check(path: path)
        guard check.problem == nil else { return false }
        if check.own { return true }
        guard case .added? = check.verdict else { return false }
        return check.sealed == true
    }
}

extension RemoteLayerPaneSession {
    /// Starts the helper this restored pane waits with, when `owner` says its code may start without a click; else the
    /// pane offers Start, as every restored one does. Only before the first start: a helper the person quit, or one that
    /// ended, stays as it is.
    func startItself(_ owner: RemoteLayerPanes) {
        guard phase == .paused, starts == 0, let source else { return }
        set(.starting) // while the code is read: a few hashes, off the main thread
        let generation = generation
        // task-owner: the session's one launch; closing or starting the tab replaces it.
        launching = Task { [weak self, weak owner] in
            let may = await owner?.startsItself(source) ?? false
            guard let self, self.generation == generation, phase == .starting, starts == 0 else { return }
            launching = nil
            if may, owner?.shuttingDown == false { start() } else { set(.paused) }
        }
    }
}
