import AppKit
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextTerminal
import Foundation

// A terminal's font zoom lives on its tab record (`tab.update` zoom, the
// font scale; state-ownership.md 2) on daemons with state resources: a new
// terminal view starts at its record's scale, and every font size change
// (keyboard, menu, palette, CLI, the workspace-wide verbs) is saved there.
extension TabContentCache {
    /// A session for `tab` that follows its record's font scale.
    func makeSession(io: any TerminalIO, tab: TabModel, daemon: DaemonService,
                     initialFrame: NSRect? = nil, initialScale: CGFloat? = nil) -> TerminalSession {
        let session = TerminalSession(io: io, ownsGeometry: true, localEcho: localEcho,
                                      historyFind: DaemonHistoryFind(daemon: daemon, surface: tab.surface),
                                      initialFrame: initialFrame, initialScale: initialScale)
        let key = tab.id
        if daemon.store.session.known {
            if daemon.store.servesStateResources, let zoom = tab.zoom { TerminalFontScale(session.surfaceView).apply(zoom) }
        } else {
            session.closeCancels.append(applyFontScaleWhenKnown(tab: key, session: session, daemon: daemon))
        }
        TerminalFontScale(session.surfaceView).observe { [weak self, weak daemon, weak session] scale in
            guard let daemon else { return }
            daemon.saveFontScale(scale, tab: session.flatMap { self?.tabKey(for: $0) } ?? key, same: TerminalFontScale.sameScale) // a stand-in's view moved to its daemon tab (`moveTerminal`)
            // Ghostty handles Cmd+=/-/0 directly, so show the same transient readout
            // as the action/palette path when the changed terminal owns the key window.
            if let surfaceView = session?.surfaceView, surfaceView.window?.isKeyWindow == true, !surfaceView.isHiddenOrHasHiddenAncestor {
                SurfaceZoomIndicator.show(percent: Int(((scale ?? 1) * 100).rounded()), in: surfaceView.window)
            }
        }
        return session
    }

    /// A session made before the store knows its tab records gives its current surface (a replay may have
    /// swapped it, cx-1bauj) its record's scale once the session stream's first snapshot arrives (cx-mer6v:
    /// a relaunch draws the launch window from the launch snapshot before the daemon answers). A surface
    /// whose font changed meanwhile (a reset too) saves its size instead; a replaced session does neither.
    private func applyFontScaleWhenKnown(tab key: String, session: TerminalSession, daemon: DaemonService) -> Task<Void, Never> {
        // task-owner: the session's close() cancels it; it also ends once the store knows its records or the daemon goes
        Task { @MainActor [weak self, weak session, weak daemon] in
            while daemon?.store.session.known == false, !Task.isCancelled { await daemon?.store.sessionStateResolved() }
            guard !Task.isCancelled, let session, let daemon, self?.existingTerminal(key)?.session === session,
                  daemon.store.servesStateResources, let tab = daemon.store.tab(id: key) else { return }
            let fontScale = TerminalFontScale(session.surfaceView)
            if fontScale.changed {
                daemon.saveFontScale(fontScale.current, tab: key, same: TerminalFontScale.sameScale)
            } else if let zoom = tab.zoom {
                fontScale.apply(zoom)
            }
        }
    }
}
