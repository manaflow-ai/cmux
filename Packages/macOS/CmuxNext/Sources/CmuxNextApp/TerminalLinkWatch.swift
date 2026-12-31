import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextTerminal
import Observation

extension TerminalCursorDefault {
    /// The user's Ghostty `cursor-style` and `cursor-style-blink`.
    @MainActor static var user: TerminalCursorDefault {
        GhosttyRuntime.shared.cursorDefaults.map { TerminalCursorDefault(style: $0.style, blink: $0.blink) } ?? .ghostty
    }
}

/// Tells one terminal view about daemon facts its stream cannot: the
/// terminal's process ended (tab `dead`, unless it is a kept tab in restart: ``TerminalViewLife``), its shell's host link is down
/// (tab `terminal_state`, a labeled stall), or the terminal or the daemon connection came
/// back (a new `connectionEpoch`, even one missed between hops), which re-attaches a disconnected view. Tells the
/// store the folder the shell reported to the view (OSC 7). Observation
/// only (re-armed after each change); nothing polls.
@MainActor
final class TerminalLinkWatch {
    private weak var store: DaemonStore?
    private weak var io: DaemonTerminalIO?
    private weak var model: TerminalSurfaceModel?
    private weak var session: TerminalSession?
    private let surface: SurfaceID
    private var epoch: Int
    /// What the view was told of its tab's life. `restarts`: the tab is a kept tab in restart, which is not ended to its view.
    private var life = TerminalViewLife()
    let restarts: @MainActor (TabModel) -> Bool
    private var stall: TerminalShellStall?
    /// The shell's folder last told to the store; only a new one is sent, so
    /// a reconnect never repeats an old view's folder onto a reused surface.
    private var directory: String?
    private var stopped = false
    private var registration: CancellableTracking.Held? // ends with the watch

    // cx-qxxu: released with its terminal, which Cmd-T's New Tab page can withdraw while its
    // action runs; a main-actor deinit's hop traps there (cx-t7hu).
    nonisolated deinit {}

    init(store: DaemonStore, surface: SurfaceID, io: DaemonTerminalIO, session: TerminalSession,
         restarts: @escaping @MainActor (TabModel) -> Bool = { _ in false }) {
        self.store = store
        self.surface = surface
        self.io = io
        self.session = session
        self.restarts = restarts
        model = session.model
        epoch = store.connectionEpoch
        if let tab = store.tab(surface: surface), life.take(dead: tab.dead, restarts: restarts(tab)) == .ended { io.processExited() }
        stall = Self.shellStall(store.tab(surface: surface))
        session.shellStall = stall
        forwardHostLoss()
        forwardDirectory()
        arm()
    }

    func stop() { stopped = true; registration = nil } // a stopped watch leaves no tracking behind

    private func arm() {
        guard !stopped, let store else { return }
        let surface = surface, restarts = restarts
        registration = CancellableTracking.track {
            _ = store.connectionState
            _ = store.tab(surface: surface).map { ($0.dead, restarts($0)) }
            _ = store.tab(surface: surface)?.end
            _ = store.tab(surface: surface)?.terminalState
            _ = model?.workingDirectory
        } onChange: { [weak self] in
            // task-owner: one hop per observed change, re-arms itself; ends with the watch
            Task { @MainActor [weak self] in self?.changed() }
        }.registration.held
    }

    private func changed() {
        guard !stopped, let store, let io else { return }
        let tab = store.tab(surface: surface)
        let nowEpoch = store.connectionEpoch
        let nowStall = Self.shellStall(tab)
        // A tab the store no longer holds changes nothing for its view.
        switch tab.map({ life.take(dead: $0.dead, restarts: restarts($0)) }) ?? .same {
        case .ended: io.processExited()
        // The daemon reported the terminal dead and now running (R41): a dead report can be transient, so the view must leave "exited".
        case .revived: io.processRevived()
        case .started: io.reconnect() // its restart landed: an attach the daemon refused meanwhile opens again at once
        case .waits: break // in restart: the daemon's answer to its attach, or the tree's change, brings it on
        case .same where store.isConnected && nowEpoch != epoch: io.reconnect()
        // The shell is reachable again: a view whose attach failed meanwhile re-attaches.
        case .same where stall != nil && nowStall == nil: io.reconnect()
        case .same: break
        }
        epoch = nowEpoch
        stall = nowStall
        session?.shellStall = nowStall
        forwardHostLoss()
        forwardDirectory()
        arm()
    }

    /// The stall a tab's `terminal_state` names: a live (not dead) terminal
    /// whose shell the daemon cannot reach now. Nil while it runs, once it
    /// ended, and from daemons that do not report the state.
    static func shellStall(_ tab: TabModel?) -> TerminalShellStall? {
        guard let tab, !tab.dead else { return nil }
        switch tab.terminalState {
        case .reconnecting?, .adopting?: return .reconnecting
        case .failed?: return .linkLost
        case .unadoptable?: return .otherBuild
        case .running?, .exited?, nil: return nil
        }
    }

    /// The banner names a lost host only while the tab is ended to its view (``TerminalViewLife``) with a `host_lost` end.
    private func forwardHostLoss() {
        let tab = store?.tab(surface: surface)
        let loss = life.ended ? Self.hostLoss(tab?.end) : nil
        guard let session else { return }
        session.restartInFlight = life.waits // in restart: an attach the session refuses meanwhile reads "Restoring…"
        TerminalLaunchErrorMessage.applyHostLoss(loss, cause: loss == nil ? nil : tab?.end?.cause.map(Self.hostLossCause),
                                                 detail: loss == nil ? nil : tab?.end?.detail, to: session)
    }

    /// The banner's evidence for a host loss's `end.cause`.
    static func hostLossCause(_ cause: TerminalTabEnd.Cause) -> TerminalHostLossCause {
        TerminalHostLossCause(signal: cause.signal, senderPid: cause.senderPid,
                              senderName: cause.senderName, panicked: cause.panicked)
    }

    /// The banner's reason for a tab `end` (nil unless the host was lost).
    static func hostLoss(_ end: TerminalTabEnd?) -> TerminalHostLoss? {
        guard let end, end.kind == .hostLost else { return nil }
        switch end.reason {
        case .sessionShutdown: return .sessionShutdown
        case .missingRecord, .incarnationMismatch: return .hostMissing
        case .restartExhausted: return .restartExhausted
        case .restartFailed: return end.launchFailure == .ptyCapacityExhausted ? .restartFailedNoFreeTerminal : .restartFailed
        case .deadBeforeAdoption, .diedDuringAdoption, .diedWithoutExitStatus, .missingExitReceipt,
             .unadoptableHostEnded, .other, nil:
            return .hostEnded
        }
    }

    private func forwardDirectory() {
        guard let reported = model?.workingDirectory, reported != directory else { return }
        directory = reported
        store?.noteTerminalDirectory(reported, surface: surface)
    }
}
