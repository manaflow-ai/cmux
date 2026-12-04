import AppKit
import CmuxNextActions
import CmuxNextCompat
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextHomeEngine
import CmuxNextHostedChief
import CmuxNextWindowRules
import typealias CmuxNextBridge.StripTabID
import CmuxEgress
import Observation

/// "Chief: Open Memory Inspector" (palette, `cmux chief memory`, MCP, and the
/// Chief settings panel's Show Memory): the built-in Memory Inspector
/// (memory-inspector-native-DESIGN.md), a native pane tab per Chief in the
/// Home right column that reads and changes the memory over the daemon
/// connection (`chief-inspect`). Arguments: `chief` (a Chief this Mac runs
/// that is not the default) or `server` (the machine id of a paired server
/// whose Chief to show); neither: this Mac's default Chief.
///
/// Fallback: with `CMUX_MEMORY_INSPECTOR_WEB=1` in the app's environment (and
/// `OPTCHAT_INSPECTOR_WEB=1` in the brain's), the old web page opens instead:
/// the local brain host serves it on 127.0.0.1 (optchat-chief
/// inspect/http.rs) behind a token traded for a one-time ticket. In the home
/// workspace it is a tab in the right column (`chat::agent::inspector_placement`,
/// a243); elsewhere a browser tab in a new column right of the focused pane's.
@MainActor
enum ChiefInspectorHandlers {
    static let actionID: ActionID = "chief.openMemoryInspector"
    /// The Home header's Memory toggle (``HomeHeaderPanels``) and the palette's Toggle Memory
    /// Inspector: closes the active window's Memory Inspector tabs when its workspace shows one,
    /// else opens one exactly as ``actionID`` (same arguments, same fallback).
    static let toggleActionID: ActionID = "chief.toggleMemoryInspector"
    /// The old web page instead of the native view (the fallback).
    static var opensWebPage: Bool { ProcessInfo.processInfo.environment["CMUX_MEMORY_INSPECTOR_WEB"] == "1" }

    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        let remotePage = ChiefInspectorPageService(services: context.services)
        context.services.pages.register(remotePage)
        let memory = ChiefMemoryPageService(services: context.services)
        context.services.pages.register(memory)
        // ChiefComputerPages.bind(into: registry, context: context)  // No Chief computer page or chief.toggleComputer. Cloud Chiefs and Chief computers are out of scope for now (local chiefs only); revisit later.
        // Not offered when the web fallback has no Chief to read here or on a paired server (as `chief.openUsage`).
        registry.bind(actionID, unavailable: { opensWebPage && !HomeBrainHost.canStart() && remoteChief(context) == nil ? ChiefInspectorStrings.noLocalChief : nil }, run: { invocation in
            if opensWebPage {
                try openWeb(invocation, remotePage: remotePage, context: context)
                return
            }
            guard let window = context.services.windows.active,
                  memory.open(route(invocation), in: window, focus: invocation.allowsViewChange) != nil else {
                throw ActionWorkFailure(RefusalStrings.noWindowOpen)
            }
        })
        registry.bind(toggleActionID, run: { invocation in
            guard let window = context.services.windows.active else { throw ActionWorkFailure(RefusalStrings.noWindowOpen) }
            if memory.closeShown(in: window) { return }
            _ = context.registry.perform(actionID, invocation: invocation)
        })
    }

    /// The Chief the invocation names (`chief`, `server`), else this Mac's default Chief.
    /// The choice is cmux-window-rules `chat::agent::memory_route` (empty values name nothing).
    static func route(_ invocation: ActionInvocation) -> ChiefMemoryRoute {
        WindowRules().memoryRoute(server: invocation.arguments["server"]?.stringValue, chief: invocation.arguments["chief"]?.stringValue)
            .flatMap(ChiefMemoryRoute.init) ?? .defaultChief
    }

    /// The old web page (the fallback): the local host's page through a
    /// ticket, or a paired server's through its daemon.
    private static func openWeb(_ invocation: ActionInvocation, remotePage: ChiefInspectorPageService,
                                context: AppActionContext) throws {
        let target = try placement(invocation, context: context)
        let muxHome = HomeBrainHost.muxHome(tag: context.services.environment.tag)
        // task-owner: one file read, one ticket request and one tab open; ends
        // with them (a caller such as `cmux action run` waits and gets the failure).
        context.registry.track(Task { @MainActor in
            do {
                // No Chief on this Mac: a paired server's Chief, through its daemon.
                if !(await Task.detached { ChiefInspectorEndpoint.exists(muxHome: muxHome) }.value),
                   let server = remoteChief(context) {
                    try openRemote(server, page: remotePage, placement: target, invocation: invocation, context: context)
                    return nil
                }
                let endpoint = try await Task.detached { try ChiefInspectorEndpoint.read(muxHome: muxHome) }.value
                let url = try await endpoint.ticketURL()
                switch target {
                case .tab(let pane): try await openAsTab(url, in: pane, context: context)
                case .newColumn(let anchor): try await openInNewColumn(url, anchor: anchor, context: context)
                }
                return nil
            } catch {
                let reason = switch error {
                case is ChiefInspectorEndpoint.Missing: ChiefInspectorStrings.noLocalChief
                case let failure as ActionWorkFailure: failure.message
                default: ChiefInspectorStrings.unreachable
                }
                context.daemon.logger.error("memory inspector: \(String(describing: error), privacy: .public)")
                context.registry.refuse(reason)
                return ActionWorkFailure(reason)
            }
        })
    }

    /// A connected paired server whose brain daemon serves `chief-inspect`.
    private static func remoteChief(_ context: AppActionContext) -> ServerMachineSession? {
        context.services.machines.servers.first { $0.daemon.supports(DaemonCapability.chiefInspect.rawValue) }
    }

    /// The remote inspector page in this window, then moved into a new
    /// column right of `anchor`'s column.
    private static func openRemote(_ server: ServerMachineSession, page: ChiefInspectorPageService,
                                   placement: Target,
                                   invocation: ActionInvocation, context: AppActionContext) throws {
        guard let window = context.services.windows.active,
              page.open(machineID: server.machineID, in: window, focus: invocation.allowsViewChange) else {
            throw ActionWorkFailure(RefusalStrings.noWindowOpen)
        }
        // In Home the page stays a tab where the window shows pages (the right column).
        guard case .newColumn(let anchor) = placement else { return }
        if let located = context.allTabs.first(where: { $0.tab.page == InternalPageID.chiefInspector.rawValue }),
           located.pane.id != anchor.id || located.pane.tabs.count > 1 {
            TabMoves.toNewColumn(located.tab, anchor: anchor, services: context.services)
        }
    }

    /// Where the tab goes: in the home workspace a tab in its right column
    /// (cmux-window-rules `chat::agent::inspector_placement`), else a new column right of
    /// ``anchorPane(_:context:)``.
    private static func placement(_ invocation: ActionInvocation, context: AppActionContext) throws -> Target {
        if let focused = context.scope(invocation).pane?.pane, let screen = homeScreen(of: focused, context: context) {
            let byHandle = Dictionary(screen.panes.map { ($0.handle.rawValue, $0) }, uniquingKeysWith: { first, _ in first })
            let columns = screen.columns.map { column in
                WindowRules.InspectorColumn(panes: column.layout.paneIDs.map(\.rawValue), dock: column.dock != nil)
            }
            switch WindowRules().inspectorPlacement(focused: focused.handle.rawValue, inHome: true, columns: columns) {
            case .tab(let handle)?: if let pane = byHandle[handle] { return .tab(pane) }
            case .newColumn(let handle)?: if let pane = byHandle[handle] { return .newColumn(rightOf: pane) }
            case nil: break
            }
        }
        return .newColumn(rightOf: try anchorPane(invocation, context: context))
    }

    /// The screen of `pane` when it is in the home workspace, else nil.
    private static func homeScreen(of pane: PaneModel, context: AppActionContext) -> ScreenModel? {
        for workspace in context.daemon.store.workspaces where workspace.isAnyHome {
            if let screen = workspace.screens.first(where: { $0.panes.contains { $0 === pane } }) { return screen }
        }
        return nil
    }

    /// Where the inspector tab goes (``placement(_:context:)``).
    enum Target {
        case tab(PaneModel)
        case newColumn(rightOf: PaneModel)
    }

    /// The pane the new column goes right of: the focused (or targeted) pane;
    /// with none (Home is shown), the last pane of the window's workspace
    /// unless that is the home workspace, else of the first user workspace.
    private static func anchorPane(_ invocation: ActionInvocation, context: AppActionContext) throws -> PaneModel {
        // The choice is cmux-window-rules `chat::agent::inspector_anchor`: a Home pane never anchors a new column
        // (a243), a user workspace does; the home workspace (kind "home") holds only the Chief conversation that the
        // Home page shows.
        let scope = context.scope(invocation)
        let pane = scope.pane, paneInHome = pane.map { homeScreen(of: $0.pane, context: context) != nil }
        // The workspace is read only where the rule reads it: a target that names nothing reports it once.
        let workspace = paneInHome != false && (invocation.target == nil || pane != nil) ? scope.workspace : nil
        let workspaces = context.daemon.store.workspaces
        let facts = { (w: WorkspaceModel) in WindowRules.AnchorWorkspace(home: w.isAnyHome, hasPane: w.screens.first?.panes.last != nil) }
        let anchor = WindowRules().inspectorAnchor(targeted: invocation.target != nil, paneInHome: paneInHome,
                                                   scopeWorkspace: workspace.map(facts), workspaces: workspaces.map(facts))
        let found: PaneModel? = switch anchor {
        case .pane?: pane?.pane
        case .scopeWorkspace?: workspace?.screens.first?.panes.last
        case .workspace(let index)?: workspaces.indices.contains(index) ? workspaces[index].screens.first?.panes.last : nil
        case .refuse?, nil: nil
        }
        guard let found else { throw ActionFailure(message: MiscHandlerStrings.noPane) }
        return found
    }

    /// A new browser tab at `url` in `pane` (Home's right column), then shown and selected.
    private static func openAsTab(_ url: URL, in pane: PaneModel, context: AppActionContext) async throws {
        guard case let browserTabs = context.services.cache.browserTabs,
              case .open(let choice) = browserTabs.resolve(requested: nil) else {
            throw ActionWorkFailure(MiscHandlerStrings.noBrowser)
        }
        let surface = try await browserTabs.open(choice, in: pane, url: url.absoluteString, profile: nil)
        await reveal(surface, context: context)
    }

    /// Shows and selects the tab of `surface` once the mirror reports it.
    private static func reveal(_ surface: SurfaceID, context: AppActionContext) async {
        let located = try? await ControlDeadline.shared.run(method: "chief-inspector.reveal", deadline: .now + .seconds(5)) { @MainActor in
            for await tab in ObservationStream({
                context.daemon.store.locatedTab(surface: surface).map { LocatedTab(tab: $0.tab, pane: $0.pane, workspace: $0.workspace) }
            }) {
                if let tab { return tab }
            }
            return nil as LocatedTab?
        }
        if let located = located ?? nil { context.reveal(located) }
    }

    /// A new browser tab at `url` in `anchor`, moved into a new column right
    /// of the anchor's column (a daemon without columns splits it to the
    /// right), then shown and selected.
    private static func openInNewColumn(_ url: URL, anchor: PaneModel, context: AppActionContext) async throws {
        let handle = anchor.handle
        let connection = try context.requireConnection()
        guard case let browserTabs = context.services.cache.browserTabs,
              case .open(let choice) = browserTabs.resolve(requested: nil, url: url) else {
            throw ActionWorkFailure(MiscHandlerStrings.noBrowser)
        }
        let surface = try await browserTabs.open(choice, in: anchor, url: url.absoluteString, profile: nil)
        let width = context.services.newColumnWidth(nextTo: anchor)
        do {
            _ = try await connection.moveTabToColumn(surface, target: .pane(handle), afterColumn: nil, width: width)
        } catch DaemonError.missingCapabilities {
            try await connection.split(handle, direction: .right, movingTab: surface)
        }
        // The mirror reports the moved tab after the reply: show it once it does.
        await reveal(surface, context: context)
    }
}

/// `optchat/inspector.json`: where the local brain host serves the inspector.
nonisolated struct ChiefInspectorEndpoint: Decodable, Equatable, Sendable {
    let url: URL
    let token: String
    /// The host process; a file whose host has exited is stale (its port may
    /// belong to another program now, so its token is never sent there).
    let pid: Int32?

    /// No usable `inspector.json`: no local Chief host, or one without an inspector.
    struct Missing: Error {}

    /// Whether a local host wrote its file (blocking: off the main actor).
    nonisolated static func exists(muxHome: URL) -> Bool {
        (try? read(muxHome: muxHome)) != nil
    }

    /// Reads the file the running host wrote; refuses when there is none
    /// (no local Chief host, or one that serves no inspector). Blocking file
    /// I/O: callers run it off the main actor.
    nonisolated static func read(muxHome: URL) throws -> ChiefInspectorEndpoint {
        let file = muxHome.appendingPathComponent("optchat/inspector.json")
        // concurrency-allow: nonisolated; the action reads it in Task.detached (bind above)
        guard let data = try? Data(contentsOf: file),
              let endpoint = try? JSONDecoder().decode(ChiefInspectorEndpoint.self, from: data),
              endpoint.url.host == "127.0.0.1",
              endpoint.pid.map(Self.isRunning) ?? true else {
            throw Missing()
        }
        return endpoint
    }

    nonisolated static func isRunning(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    /// The page's URL with a fresh one-time ticket (`GET /api/ticket` with the token).
    func ticketURL(session: URLSession = CmuxEgress.shared(site: "CmuxNextApp.ChiefInspectorHandlers")) async throws -> URL {
        var request = URLRequest(url: url.appendingPathComponent("api/ticket"), timeoutInterval: 5)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.userAuthenticationRequired) }
        let ticket = try JSONDecoder().decode(Ticket.self, from: data).ticket
        return Self.pageURL(base: url, ticket: ticket)
    }

    static func pageURL(base: URL, ticket: String) -> URL {
        var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) ?? URLComponents()
        parts.path = "/"
        parts.queryItems = [URLQueryItem(name: "ticket", value: ticket)]
        return parts.url ?? base
    }

    private struct Ticket: Decodable { let ticket: String }
}

enum ChiefInspectorStrings {
    static var pageTitle: String {
        String(localized: "handlers.chief.inspector.pageTitle", defaultValue: "Chief Memory", table: "MiscHandlers", bundle: .module.inAppLanguage)
    }
    static var serverOffline: String {
        String(localized: "handlers.chief.inspector.serverOffline",
               defaultValue: "The server with this Chief is not connected.", table: "MiscHandlers", bundle: .module.inAppLanguage)
    }
    static var noLocalChief: String {
        String(localized: "handlers.chief.inspector.noLocalChief",
               defaultValue: "The Memory Inspector shows a Chief that runs on this Mac. Start the Chief (send it a message in Chief), then try again.",
               table: "MiscHandlers", bundle: .module.inAppLanguage)
    }
    static var unreachable: String {
        String(localized: "handlers.chief.inspector.unreachable",
               defaultValue: "The Chief's Memory Inspector did not answer. Restart cmux to restart the Chief, then try again.",
               table: "MiscHandlers", bundle: .module.inAppLanguage)
    }
}

extension InternalPageID {
    /// The Chief's profile page with its computer (cmux issue 31488): one pane tab per conversation.
    nonisolated static let chiefComputer = InternalPageID(rawValue: "chief-computer")
}

/// The Chief's large computer pages (CmuxNextHostedChief's ChiefComputerPages) as the pane beside Home's
/// internal page. The settings popover's Expand and the palette's Chief: Toggle Computer open them.
extension ChiefComputerPages: InternalPageProvider {
    var page: InternalPageID { .chiefComputer }
    var title: String { HomeEngineStrings.computerPageTitle }
    var symbol: String { "desktopcomputer" }
    func makeView(for key: String, in window: WindowController?) -> NSView { makeView(for: key) }

    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        let service = ChiefComputerPages(host: context.services)
        service.onClose = { [weak service, weak services = context.services] in
            if let window = services?.windows.active { _ = service?.closeShown(in: window) }
        }
        context.services.pages.register(service)
        registry.bindEffect(ChiefComputerWiring.toggleActionID, requires: nil, effect: { invocation in
            guard let window = context.services.windows.active else { return .refused(RefusalStrings.noWindowOpen) }
            if invocation.arguments["open"]?.stringValue != "1", service.closeShown(in: window) { return .done }
            // The palette names no conversation: the Chief Home shows first.
            guard let conversation = invocation.arguments["conversation"]?.stringValue ?? context.services.home.defaultChiefConversation, !conversation.isEmpty,
                  service.open(conversation, in: window, focus: invocation.allowsViewChange) != nil else {
                return .refused(RefusalStrings.noWindowOpen)
            }
            return .done
        })
    }

    @discardableResult
    func open(_ conversation: String, in window: WindowController?, focus: Bool) -> String? {
        guard let services = host as? AppServices, let window, let content = window.workspaceContent else { return nil }
        for model in content.modelPanes {
            let keys = services.pages.tabIDs(in: model.id) + model.tabs.compactMap { services.pages.storeKey(of: $0.id) }
            if let shown = key(showing: conversation, among: keys) {
                if focus, let pane = content.controller(for: model) {
                    pane.select(services.pages.stripID(showing: shown, in: pane) ?? StripTabID(shown))
                    pane.focusContent()
                }
                return shown
            }
        }
        nextRoute = conversation
        defer { nextRoute = nil }
        guard services.pages.openNew(.chiefComputer, in: window, focus: focus) != nil else { return nil }
        return key(showing: conversation)
    }

    /// Whether the workspace `window` names shows a profile tab: an observable read.
    func isShown(in window: WindowController) -> Bool {
        _ = window.state.workspaceID
        guard let content = window.workspaceContent, let services = host as? AppServices else { return false }
        let tabs = content.workspace.screens.flatMap(\.panes).flatMap(\.tabs)
        if tabs.contains(where: { $0.page == InternalPageID.chiefComputer.rawValue }) { return true }
        return services.pages.tab(of: .chiefComputer, inPanes: content.modelPanes.map(\.id)) != nil
    }

    /// Closes the profile tabs of the workspace `window` names; false when it shows none.
    func closeShown(in window: WindowController) -> Bool {
        guard let services = host as? AppServices, let content = window.workspaceContent else { return false }
        var closed = false
        for model in content.modelPanes {
            guard let pane = content.controller(for: model) else { continue }
            let store = model.tabs.filter { $0.page == InternalPageID.chiefComputer.rawValue }.map { StripTabID($0.id) }
            let local = services.pages.tabIDs(in: model.id).filter { LocalPageTab.page(of: $0) == .chiefComputer }.map { StripTabID($0) }
            guard !(store + local).isEmpty else { continue }
            pane.close(store + local)
            closed = true
        }
        return closed
    }
}
