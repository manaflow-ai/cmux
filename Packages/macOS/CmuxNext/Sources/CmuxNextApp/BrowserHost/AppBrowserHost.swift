import AppKit
import CmuxNextAgentCursor
import CmuxNextBrowser
import CmuxNextBrowserAutomation
import CmuxNextBrowserHost
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextSettings
import Foundation
import Observation
import os

/// The app as the browser host's engine provider (plans/cmux-next/browser-host.md,
/// step c3): the provider bridge, the WebKit driver behind it, and the app's
/// tab, access, relay and agent-mark sources. The provider holds its sources
/// weakly; this object keeps them.
final class AppBrowserHost {
    let provider: BrowserHostProvider
    let driver: WebKitDriver
    private let credentials: AppProviderCredentials
    let tabs: AppBrowserHostTabs
    private let relay: AppDevToolsRelay
    private weak var services: AppServices?
    /// Lease frames to every content's agent cursor (agent-cursor.md section 3).
    private let cursorLeases: AgentCursorLeaseFanOut
    private var leaseObservation: ProviderLeaseObservation?
    /// `input {event}` frames to the owning window's agent cursor (agent-cursor.md section 2).
    private let inputBridge: AgentCursorInputBridge
    private var inputObservation: ProviderInputObservation?
    private var inputLeaseObservation: ProviderLeaseObservation?
    /// Follows `browser.showAgentCursor` (`follow(_:)`).
    private var agentCursorSettingObservation: Task<Void, Never>?
    /// The agent cursor of `cmux browser <tab>` page commands.
    let pageInputCursor: AppPageInputCursor
    /// What each tab's lease shows on its page and tab, and the person's Take over and Hand back.
    let leaseBoard: BrowserAgentLeaseBoard

    init(services: AppServices, installID: String = AppBrowserHost.installID()) {
        self.services = services
        pageInputCursor = AppPageInputCursor(services: services)
        leaseBoard = .shared
        let tabs = AppBrowserHostTabs(services: services)
        let relay = AppDevToolsRelay(services: services, marking: tabs)
        relay.drivable = { [weak tabs] id in tabs?.isDrivable(id) ?? false }
        relay.renderWindows = tabs.renderWindows
        let driver = WebKitDriver(provider: tabs)
        driver.cookieBackups = CookieBackups.app(bundleID: services.environment.launch.bundleID, loginKeychain: services.loginKeychain)
        let credentials = AppProviderCredentials(daemon: services.daemon)
        self.credentials = credentials
        self.tabs = tabs
        self.relay = relay
        self.driver = driver
        cursorLeases = AgentCursorLeaseFanOut(models: { [weak services] in
            guard let services else { return [] }
            return AgentCursorWiring.slots(in: services)
        })
        inputBridge = AgentCursorInputBridge(
            publisher: { [weak services, weak tabs] targetID in
                guard let services, let workspaceID = tabs?.workspaceID(ofTab: targetID) else { return nil }
                return Self.window(ofWorkspace: workspaceID, in: services)?.agentCursor.publisher
            },
            publishers: { [weak services] in
                guard let services else { return [] }
                return services.windows.controllers.map(\.agentCursor.publisher)
            })
        provider = BrowserHostProvider(
            identity: ProviderIdentity(providerID: "cmux-app:\(services.environment.launch.bundleID)", installID: installID),
            credentials: credentials, tabs: tabs, access: tabs, driver: driver, relay: relay, marking: tabs, opener: tabs)
        provider.onAgentBundle = { [driver] bundle, _ in
            // A new bundle: driven tabs install it again on their next call.
            guard driver.agentBundle != bundle else { return }
            driver.detach()
            driver.agentBundle = bundle
        }
        provider.onTabGone = { [driver] targetID in driver.tabClosed(BrowserTabID(rawValue: targetID)) }
        services.cache.pageRequests.downloads.onDownload = { [weak provider] item, tab in
            Self.report(item, tab: tab, to: provider)
        }
        services.cache.pageRequests.openers.onChildPlaced = { [weak services, weak provider] child, opener in
            guard let services, let provider, let tab = services.locateTab(surface: child),
                  let parent = services.locateTab(surface: opener) else { return }
            provider.reportTabCreated(targetID: tab.id, openerTargetID: parent.id)
        }
        leaseObservation = provider.observeLeases { [cursorLeases, leaseBoard, weak services] targetID, lease in
            // A page an agent holds never freezes or hibernates (smarter hibernation, msg 9103).
            services?.cache.hibernation?.noteLease(targetID, held: lease != nil)
            AgentCursorPresenceColors.shared.leaseChanged(target: targetID, session: lease?.session, terminal: lease?.terminal)
            cursorLeases.leaseChanged(target: targetID, session: lease?.session, wireState: lease?.state)
            leaseBoard.set(lease.map(Self.boardLease), for: targetID)
        }
        // The page's Take Over and Hand Back: the person's `lease.user` ops (origin user, host-applied).
        leaseBoard.perform = { [weak provider] action, targetID in
            provider?.requestLeaseAction(action == .takeOver ? .takeOver : .handBack, targetID: targetID)
        }
        leaseBoard.color = { [weak services] session in
            NSColor(cgColor: AgentCursorPresenceColors.shared.color(for: session, store: services?.daemon.store)) ?? .controlAccentColor
        }
        inputObservation = provider.observeInputs { [inputBridge, weak services] event in
            // An agent's click, key or typing is a user gesture for the tab's
            // automatic downloads, as a person's is.
            if let target = Self.gestureTarget(of: event) {
                switch services?.cache.existingBrowser(target)?.tab {
                case let page as CEFTab: page.automaticDownloads.userGesture()
                case let page as WebKitTab: page.automaticDownloads.userGesture()
                default: break
                }
            }
            guard let data = try? JSONSerialization.data(withJSONObject: event.foundationValue) else { return }
            inputBridge.receive(data)
        }
        inputLeaseObservation = provider.observeLeases { [inputBridge] targetID, lease in
            inputBridge.leaseChanged(target: targetID, session: lease?.session, wireState: lease?.state)
        }
        // What a type or key input types goes to the window that will draw
        // it, beside the event (its keystroke caption).
        inputBridge.onTyping = { [weak services, weak tabs] event, typing in
            guard let services, let workspaceID = tabs?.workspaceID(ofTab: event.targetID) else { return }
            Self.window(ofWorkspace: workspaceID, in: services)?.agentCursor.noteTyping(typing, for: event)
        }
    }

    /// Follows `browser.showAgentCursor`: off, agent inputs draw nothing and
    /// every window's agent cursors go; on again, the next input draws.
    func follow(_ settings: SettingsController) {
        agentCursorSettingObservation?.cancel()
        // task-owner: lives as long as the host; event-driven (Observation)
        agentCursorSettingObservation = Task { [weak self] in
            for await shown in ObservationStream({ settings.snapshot.browserShowAgentCursor }) {
                guard let self else { return }
                self.inputBridge.isEnabled = shown
                if !shown, let services = self.services {
                    for slot in AgentCursorWiring.slots(in: services) { slot.removeAll() }
                }
            }
        }
    }

    /// Starts the provider (it dials once the daemon gives credentials) and keeps a person's input off a
    /// page an agent drives (``BrowserAgentLeaseBoard/blocksInput(_:keyWindow:)``): input never takes a tab
    /// from its agent; the page's Take over does (Lawrence 2026-12-03).
    func start() {
        tabs.start()
        provider.start()
        // AppServices.settings follows from its didSet; a controller set before the host is followed here.
        if let settings = services?.settings { follow(settings) }
        watchDaemonConnection()
        (NSApp as? CmuxApplication)?.pageInputGuard = { [leaseBoard] event, keyWindow in
            leaseBoard.blocksInput(event, keyWindow: keyWindow)
        }
    }

    /// Each daemon connection (a launch, a reconnect, a new daemon) may bring a new browser
    /// host: the provider asks for fresh credentials and reconnects when they differ. Event
    /// driven: it re-arms an observation of the store's connection state.
    private func watchDaemonConnection() {
        guard let store = services?.daemon.store else { return }
        withObservationTracking {
            _ = store.connectionState
        } onChange: { [weak self] in
            // task-owner: one hop per observed change, re-arms itself; ends with the host
            Task { @MainActor [weak self] in
                self?.provider.credentialsChanged()
                self?.watchDaemonConnection()
            }
        }
    }

    /// The content that shows or parks `workspaceID`: its window's shown content first.
    /// The window that shows `workspaceID`, else one that keeps it parked or lists it (a parked one
    /// released under memory pressure): its window-level cursor slot draws the workspace's agent cursors.
    static func window(ofWorkspace workspaceID: String, in services: AppServices) -> WindowController? {
        let controllers = services.windows.controllers
        if let shown = controllers.first(where: { $0.content?.workspace.id == workspaceID }) { return shown }
        return controllers.first { controller in controller.parked[workspaceID] != nil }
            ?? controllers.first { services.windows.registry.members(of: $0.state.id).contains(workspaceID) }
    }

    /// A lease frame as the page and tab show it: the agent's cursor-tag name, who holds the tab.
    static func boardLease(_ lease: ProviderLease) -> BrowserAgentLeaseBoard.Lease {
        BrowserAgentLeaseBoard.Lease(agent: AgentCursorSessionLabel(sessionID: lease.session, unnamed: AgentCursorTagLinks.unnamed).text,
                                     session: lease.session,
                                     agentDrives: BrowserAgentLeaseBoard.Lease.agentDrives(wireState: lease.state),
                                     agentWaits: lease.waiting)
    }

    /// One provider per install: a random id kept in the app's defaults.
    static func installID(defaults: UserDefaults = .standard) -> String {
        let key = "cmux.next.browserHost.installID"
        if let existing = defaults.string(forKey: key), !existing.isEmpty { return existing }
        let id = "inst_" + UUID().uuidString.lowercased()
        defaults.set(id, forKey: key)
        return id
    }
}

/// The provider endpoint from the daemon's `browser-host-provider` (step c2), asked over the
/// app's own daemon connection (the verified app connection; the daemon refuses every other
/// caller). Nil while there is no connection, the daemon has no such command, or it has no
/// browser host; the provider then stays idle until ``AppBrowserHost`` reports a new connection.
final class AppProviderCredentials: ProviderCredentialsSource {
    private weak var daemon: DaemonService?

    init(daemon: DaemonService?) { self.daemon = daemon }

    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "browser-host")

    func providerCredentials() async -> ProviderCredentials? {
        guard let daemon, daemon.supports(DaemonCapability.browserHostProvider.rawValue),
              let connection = daemon.connection else { return nil }
        let reply: BrowserHostProviderRequest.Response
        do {
            reply = try await connection.request(BrowserHostProviderRequest())
        } catch {
            // The refusal code only (origin.forbidden: not a verified app connection;
            // engine_unavailable: no host binary or no start); a reply never reaches the log.
            logger.notice("browser host credentials refused: \(Self.code(of: error), privacy: .public)")
            return nil
        }
        return ProviderCredentials(socketPath: reply.socket, secret: ProviderSecret(reply.secret), hostPID: reply.hostPID,
                                   listenerPID: reply.listenerPID)
    }

    /// The daemon's error code of a refused request, else the error's kind.
    static func code(of error: any Error) -> String {
        if case DaemonError.command(_, _, let code?, _, _) = error { return code }
        return String(describing: type(of: error))
    }
}

extension AppBrowserHost {
    /// `automation.input` kinds that are a user gesture on their tab (each
    /// starts with a mouse down or a key press).
    static let gestureKinds: Set<String> = ["click", "double_click", "right_click", "drag", "key", "type"]

    /// The tab an agent's input event is a user gesture on, nil for a move,
    /// a scroll or an event without a tab.
    static func gestureTarget(of event: DriverJSON) -> String? {
        guard case .object(let fields) = event, case .string(let kind)? = fields["kind"], gestureKinds.contains(kind),
              case .string(let target)? = fields["target_id"] else { return nil }
        return target
    }

    /// Reports a download of tab `tab` to the host: its start now, its end
    /// once (the saved file, or why it ended).
    static func report(_ item: BrowserDownload, tab: String, to provider: BrowserHostProvider?) {
        let id = item.id.uuidString.lowercased()
        // Started once the engine knows the page's suggested name (WebKit
        // learns it after the download began); always before the end.
        item.onNamed { [weak provider] item in
            provider?.reportDownloadStarted(targetID: tab, downloadID: id, url: item.sourceURL?.absoluteString ?? "",
                                            suggestedFilename: item.suggestedFilename)
        }
        item.onFinish { [weak provider] item in
            switch item.status {
            case .finished:
                provider?.reportDownloadFinished(targetID: tab, downloadID: id, path: item.destination?.path, error: item.destination == nil ? "the download has no file" : nil)
            case .failed(let reason), .blocked(let reason):
                provider?.reportDownloadFinished(targetID: tab, downloadID: id, path: nil, error: reason)
            case .cancelled:
                provider?.reportDownloadFinished(targetID: tab, downloadID: id, path: nil, error: "canceled")
            case .inProgress:
                break
            }
        }
    }
}
