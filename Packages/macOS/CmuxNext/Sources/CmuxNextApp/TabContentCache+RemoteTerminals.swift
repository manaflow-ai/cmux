import AppKit
import CmuxNextDaemon
import CmuxNextRemote
import CmuxNextTerminal

/// Surfaces of remote-terminal tabs (plans/cmux-next/data-model.md 1.2b):
/// the tab lives in one session's layout, its terminal on another, so the
/// surface is keyed by the tab (like every surface) but attaches over the
/// terminal's own session by its public id, with no tab there.
extension TabContentCache {
    /// The surface for remote-terminal tab `key`, attached to terminal
    /// `resource` on `daemon` (created on demand; replaced when the
    /// terminal's session restarted or the reference changed).
    func remoteTerminal(for tab: TabModel, ref: RemoteTerminalRef, resource: ResourceID, daemon: DaemonService,
                        size: CellSize?, targetSize: CellSize? = nil,
                        initialFrame: NSRect? = nil, initialScale: CGFloat? = nil) -> TerminalEntry? {
        let key = tab.id
        guard let generation = daemon.store.generation else { return nil }
        let identity = daemon.remoteTerminalIdentity(ref, resource: resource), validity = "\(identity)#\(generation.rawValue)"
        if let entry = terminals[key], entry.validity == validity { return entry }
        let carried = terminals[key]?.session.carriedFrame(for: identity) // the same terminal's frame until the new view draws
        discardTerminal(key)
        let render = ledger.isRendering(key)
        let resolved = targetSize ?? size
        let target = DaemonTerminalIO.Target(
            attachment: .unplaced(terminalResourceID: resource, generation: generation),
            initialSize: resolved ?? CellSize(cols: 80, rows: 24),
            targetSize: render ? targetSize : nil)
        let io = DaemonTerminalIO(target: target, resizes: resizes, visible: render, remoteShell: !daemon.isLocal, uploadsPasteboardFiles: daemon.machineID != "local", viewer: ServerReach.isJoinedMac(machineID: daemon.machineID), startsNothing: ServerReach.isJoinedMac(machineID: daemon.machineID),
                                  policyBlocked: daemon.policyBlock.check, endpoint: { let endpoint = try await daemon.endpoint(); try await ParkedTerminal.refuse(.terminal(resource), in: daemon.store, viewer: ServerReach.isJoinedMac(machineID: daemon.machineID)); return endpoint })
        let session = TerminalSession(io: io, ownsGeometry: true, localEcho: localEcho,
                                      initialFrame: initialFrame, initialScale: initialScale)
        session.showsTerminal(identity, carrying: carried)
        // Its link state is the terminal's session's; it has no tab there.
        let entry = TerminalEntry(validity: validity, session: session, io: io,
                                  store: daemon.store, surface: TerminalAttachment.unresolvedSurface)
        terminals[key] = entry
        session.delegate = sessionDelegate
        session.isRenderingSuspended = !render
        contentDidMount(key)
        return entry
    }

    /// Drops `key`'s surface (its session went away, or the tab closed);
    /// the pane presenting it lets the view go first.
    func discardTerminal(_ key: String) {
        guard let stale = terminals.removeValue(forKey: key) else { return }
        if let owner = ledger.remove(key) { presenters[owner]?.value?.surfaceWasDisplaced(key) }
        applyLifecycle(lifecycle.send(.removed(key)))
        pendingMounts[key] = nil
        stale.close()
    }
}
