import CmuxNextDaemon
import CmuxNextCompat

/// The terminal view of a pane Cmd+D shows before the daemon replied
/// (plans/cmux-next/remote-state-ownership.md S3): keyed by its client-minted tab id, so the
/// daemon's tab under the same id reuses the view and its session (no surface swap), and the
/// view attaches only then (``TerminalTargetGate``).
extension TabContentCache {
    /// The one confirm: `entry` attaches when its tab gets its daemon surface (no pane applies), in its
    /// own turn (nothing re-enters a presentation), reported to ``onTerminalConfirmed``.
    func awaitConfirm(_ entry: TerminalEntry, of tab: TabModel, daemon: DaemonService) {
        entry.confirmation?.cancel()
        entry.confirming = tab
        entry.confirmation = Task { [weak self, weak entry, weak tab, weak daemon] in
            for await surface in ObservationStream({ [weak tab] in tab?.surface }) where surface.map(ProvisionalTab.isProvisional) != true { break }
            guard !Task.isCancelled, let self, let entry, let tab, let daemon, self.terminals[tab.id] === entry else { return }
            let target = TerminalAttachment.Target(surface: tab.surface, terminalResourceID: tab.terminalResourceID, generation: daemon.store.generation)
            entry.confirm(validity: daemon.terminalViewValidity(of: tab), target: target,
                          store: daemon.store)
            entry.session.showsTerminal(daemon.terminalIdentity(of: tab), carrying: nil) // a restart then carries its frame
            self.goneTabs.track(tab.id, in: daemon.store) { [weak self] in self?.release($0) }
            self.onTerminalConfirmed?(tab, daemon)
        }
    }

    /// Stand-in tab `key`'s terminal view becomes daemon tab `tab`'s (a new terminal tab, Ctrl-`: the daemon's
    /// tab has its own id, unlike a split's): the same view, session and gated IO, attached by the one confirm,
    /// so the reply makes no second surface. False when the stand-in has no waiting view or `tab` has one.
    func moveTerminal(_ key: String, to tab: TabModel, daemon: DaemonService) -> Bool {
        guard terminals[tab.id] == nil, !ProvisionalTab.isProvisional(surface: tab.surface),
              let entry = terminals[key], entry.gate != nil else { return false }
        terminals[key] = nil // `release` frees what the stand-in's key held, not its view
        release(key, displacing: false)
        attachAhead.drop(tab.id)
        terminals[tab.id] = entry
        contentDidMount(tab.id)
        awaitConfirm(entry, of: tab, daemon: daemon) // its daemon surface is known: the confirm attaches it in its own turn
        return true
    }
}
