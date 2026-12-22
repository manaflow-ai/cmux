import AppKit
import CmuxNextBridge
import CmuxNextCloudUI
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextTerminal
import CmuxNextTerminalSharing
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
                                      historyFind: io is ManualTerminalIO ? nil : DaemonHistoryFind(daemon: daemon, surface: tab.surface),
                                      initialFrame: initialFrame, initialScale: initialScale)
        let key = tab.id
        let savesZoom = !(io is ManualTerminalIO)
        if daemon.store.session.known {
            if daemon.store.servesStateResources, let zoom = tab.zoom { TerminalFontScale(session.surfaceView).apply(zoom) }
        } else if savesZoom {
            session.closeCancels.append(applyFontScaleWhenKnown(tab: key, session: session, daemon: daemon))
        }
        TerminalFontScale(session.surfaceView).observe { [weak daemon, weak session] scale in
            guard let daemon else { return }
            if savesZoom { Self.saveFontScale(scale, tab: key, daemon: daemon) }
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
                Self.saveFontScale(fontScale.current, tab: key, daemon: daemon)
            } else if let zoom = tab.zoom {
                fontScale.apply(zoom)
            }
        }
    }

    /// Saves `scale` on the record of tab `key` when it differs.
    static func saveFontScale(_ scale: Double?, tab key: String, daemon: DaemonService) {
        guard daemon.store.servesStateResources, let tab = daemon.store.tab(id: key),
              let resource = tab.resourceID, !TerminalFontScale.sameScale(tab.zoom, scale) else { return }
        let zoom: FieldUpdate<Double> = scale.map(FieldUpdate.set) ?? .clear
        daemon.send("tab.update") { try await $0.state.updateTabRecord(resource, zoom: zoom) }
    }
}

extension StudioTerminal: ManualTerminalSource {
    func bindSurface(_ session: TerminalSession, io: ManualTerminalIO) {
        hasPresented = { [weak session] in session?.hasPresented($0, requireFocus: $1) == true }
        emit = { [weak io] message in
            let event: TerminalIOEvent = switch message {
            case .replay(let bytes): .replay(bytes)
            case .output(let bytes): .output(bytes)
            case .presentationFence(let token): .presentationFence(token)
            case .starting: .status(.starting)
            case .connected: .status(.connected)
            case .offline: .status(.disconnected(.connectionLost, reconnecting: true))
            case .failed: .status(.disconnected(.attachFailed, reconnecting: false))
            case .displaced: .status(.disconnected(.streamEnded, reconnecting: false))
            case .exited: .exited
            }
            return io?.emit(event) == true
        }
    }
}

extension TabContentCache {
    func mountTerminal(for tab: TabModel, daemon: DaemonService, device: StudioDevice?, visible: Bool,
                       validity: String, frame: NSRect?, scale: CGFloat?) -> TerminalEntry {
        let terminal = device?.makeTerminal(for: tab.id)
        let io = ManualTerminalIO(terminal)
        let session = makeSession(io: io, tab: tab, daemon: daemon, initialFrame: frame, initialScale: scale)
        let entry = TerminalEntry(validity: validity, session: session, io: io, store: daemon.store, surface: tab.surface)
        terminals[tab.id] = entry
        session.delegate = sessionDelegate
        session.isRenderingSuspended = !visible
        if let terminal {
            terminal.bindSurface(session, io: io)
            device?.mount(terminal)
        }
        contentDidMount(tab.id)
        return entry
    }

    /// startup-tti: a visible pane waiting for its surface starts its attach now (`visible == false` sends `size: nil` so hidden prewarm never resizes the PTY).
    @discardableResult func attachAhead(_ tab: TabModel, daemon: DaemonService, visible: Bool = true, targetSize: CellSize? = nil) -> Bool { guard pageRequests.services?.machines.studioDaemon !== daemon, terminals[tab.id] == nil, tab.kind == .pty, !tab.dead, !ProvisionalTab.isProvisional(surface: tab.surface) else { return false }; return attachAhead.start(tab.id, validity: daemon.terminalViewValidity(of: tab)) { newIO(for: tab, daemon: daemon, visible: visible, gate: nil, targetSize: visible ? targetSize : nil) } }
    func newIO(for tab: TabModel, daemon: DaemonService, visible: Bool, gate: TerminalTargetGate?, targetSize: CellSize? = nil) -> DaemonTerminalIO {
        DaemonTerminalIO(target: DaemonTerminalIO.Target(attachment: TerminalAttachment.Target(surface: tab.surface, terminalResourceID: tab.terminalResourceID, generation: daemon.store.generation), initialSize: targetSize ?? tab.size ?? CellSize(cols: 80, rows: 24), targetSize: visible ? targetSize : nil, cursorDefault: .user),
                         resizes: resizes, visible: visible, gate: gate, creatingInput: gate.flatMap { gate in daemon.creatingInput(tab.terminalID) { gate.isResolved } }, remoteShell: !daemon.isLocal, uploadsPasteboardFiles: daemon.machineID != "local",
                         burstTrace: pageRequests.services?.burstTrace, policyBlocked: daemon.policyBlock.check, endpoint: { try await daemon.attachEndpoint() })
    }
}
