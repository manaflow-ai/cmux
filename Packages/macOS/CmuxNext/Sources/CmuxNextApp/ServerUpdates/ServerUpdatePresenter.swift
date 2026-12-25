import AppKit
import CmuxNextActions
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextSettings
import CmuxNextUpdater

/// Shows "Update ready for cmux-tui" (Restart) as a toast on the active window; its button restarts, asking first
/// only when something would be lost (ServerRestartAsk), and reports the result (plans/cmux-next/server-updates-DESIGN.md).
/// It never restarts on its own: skew only shows the toast, never for a daemon the launch hands off.
@MainActor
final class ServerUpdatePresenter {
    let servers: ServerUpdateCoordinator
    /// The socket and Tailscale address Settings > Server shows beside the handshakes.
    let facts = ServerSettingsFacts()
    private let tailnet: ServerTailnetSource
    private let daemon: DaemonService
    private let activeWindow: @MainActor () -> NSWindow?
    private var loginNotice: DaemonGeneration?
    private var shown: [String: CmuxToastHandle] = [:]
    /// Notices whose confirm or restart is running: their toast does not show again meanwhile.
    private var busy: Set<String> = []
    private var observers: [Task<Void, Never>] = []

    init(daemon: DaemonService, defaults: UserDefaults, tailnet: ServerTailnetSource = .app(),
         activeWindow: @escaping @MainActor () -> NSWindow?) {
        self.daemon = daemon
        self.tailnet = tailnet
        self.activeWindow = activeWindow
        servers = ServerUpdateCoordinator(restarter: AppServerRestarter(daemon: daemon),
                                          snoozes: ServerUpdateSnoozeStore(defaults: defaults))
    }

    /// Follows the daemon's handshakes and the notices until the app quits, and binds
    /// Restart cmux-tui… (palette, `cmux settings restart-server`, MCP) to the same confirm.
    func start(registry: ActionRegistry) {
        guard observers.isEmpty else { return }
        registry.bind("palette.restartServer", run: { [weak self] run in self?.confirmRestart(byPerson: run.origin == .user && !run.viaControlSocket) })
        let daemon = daemon
        let servers = servers
        observers.append(Task { [weak self] in
            for await (identity, replacing) in ObservationStream({ (daemon.identity, daemon.replacingDaemon) }) {
                guard let identity else { continue }
                servers.report(ServerHandshake(daemon: identity, host: .local), appCapabilities: ServerHandshake.appCmuxTUICapabilities,
                               bundledBuild: nil, handingOff: identity.generation == replacing)
                self?.sync()
                await self?.refreshFacts()
            }
        })
        observers.append(Task { [weak self] in
            for await _ in ObservationStream({ servers.holdsOffers ? [] : servers.notices }) { self?.sync() }
        })
    }

    /// Settings > Server: a row per server heard from, with the socket and tailnet address.
    var settingsReport: ServerSettingsReport {
        servers.settingsReport(socketPath: facts.socketPath, tailnetAddress: facts.tailnetAddress)
    }

    /// The host lists' `server` (reading it registers the Observation dependencies the page watches).
    var settingsPageJSON: CmuxNextSettings.JSONValue { ServerSettingsPageJSON(report: settingsReport).json }

    /// Re-reads the socket and the Tailscale address (after a handshake).
    private func refreshFacts() async {
        facts.socketPath = await daemon.connection?.endpoint?.socketPath
        facts.tailnetAddress = await tailnet.address()
    }

    /// Restart… on a Settings row: the same confirm as the toast. Only the local cmux-tui can
    /// restart from here yet (`AppServerRestarter`).
    func confirmRestart(kind: ServerKind, host: ServerHost) {
        guard kind == .cmuxTUI, host == .local else { return }
        confirmRestart()
    }

    /// Shows a toast for each notice not shown yet, once the connection held; ends those whose notice went.
    func sync() {
        let notices = servers.notices
        let ids = Set(notices.map(\.id))
        for (id, handle) in shown where !ids.contains(id) {
            shown[id] = nil
            handle.dismiss()
        }
        guard !servers.holdsOffers, let window = activeWindow() else { return }
        if let generation = daemon.loginHandoffFailure, daemon.identity?.generation == generation,
           loginNotice != generation {
            loginNotice = generation
            let message = String(localized: "server.loginHandoffFailed",
                                 defaultValue: "The terminal server is still in your previous Mac login. Finish active work, then restart cmux-tui from the command palette.",
                                 table: "Server", bundle: .module.inAppLanguage)
            _ = CmuxToastCenter.shared.show(CmuxToast(id: "server-login", message: message, duration: CmuxToast.untilClosed), in: window)
        }
        for notice in notices where shown[notice.id] == nil && !busy.contains(notice.id) {
            show(notice, in: window)
        }
    }

    /// Restart cmux-tui… from the palette, CLI or MCP: the same confirm as the toast's button,
    /// for the current notice or, with none, a plain restart.
    func confirmRestart(byPerson: Bool = false) {
        guard let window = activeWindow() else { return }
        let notice = servers.notices.first { $0.kind == .cmuxTUI && $0.host == .local }
            ?? ServerUpdateNotice(kind: .cmuxTUI, host: .local,
                                  serverBuild: servers.handshake(.cmuxTUI, host: .local)?.build,
                                  missingCapabilities: [], gainedFeatures: [],
                                  impact: ServerRestartImpact(kind: .cmuxTUI, keepsWork: true))
        shown[notice.id]?.dismiss()
        confirm(notice, in: window, byPerson: byPerson)
    }

    private func show(_ notice: ServerUpdateNotice, in window: NSWindow) {
        let toast = CmuxToast(id: "server-update.\(notice.id)", message: notice.toastMessage, detail: notice.toastDetail,
                              action: CmuxToast.Action(title: notice.toastButtonTitle), duration: CmuxToast.untilClosed)
        let handle = CmuxToastCenter.shared.show(toast, in: window)
        shown[notice.id] = handle
        handle.onAction = { [weak self] in self?.confirm(notice, in: window, byPerson: true) }
        handle.onDismiss = { [weak self, weak handle] reason in
            guard let self, let handle, self.shown[notice.id] === handle else { return }
            self.shown[notice.id] = nil
            // The close button snoozes this server build; a replaced or action-ended toast does not.
            if reason == .closed { self.servers.snooze(notice) }
        }
    }

    /// Asks at most once (``ServerRestartAsk``): with nothing to lose the click restarts at once.
    private func confirm(_ notice: ServerUpdateNotice, in window: NSWindow, byPerson: Bool) {
        busy.insert(notice.id)
        ServerRestartAsk.run(notice, blockers: daemon.currentRelaunchBlockers(tabActivity: StatusMapping.shared.relaunchTabActivity), byPerson: byPerson, ask: { spec, answered in
            _ = CmuxDialogCenter.shared.present(spec, in: .window(window)) { answered($0.button == "restart") }
        }, restart: { [weak self] in self?.restart(notice) }, declined: { [weak self] in self?.busy.remove(notice.id); self?.sync() })
    }

    /// Runs the confirmed restart and says how it went; a failure's Try Again runs it again.
    private func restart(_ notice: ServerUpdateNotice) {
        busy.insert(notice.id)
        Task { @MainActor in
            let outcome = await self.servers.restart(notice)
            self.busy.remove(notice.id)
            let result = outcome.toast(id: "server-update.result.\(notice.kind.rawValue)", serverLabel: notice.serverLabel)
            if let window = self.activeWindow() { CmuxToastCenter.shared.show(result, in: window).onAction = { [weak self] in self?.restart(notice) } }
            self.sync()
        }
    }
}
