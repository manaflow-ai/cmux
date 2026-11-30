import CmuxNextActions
import CmuxNextAgentActivity
import CmuxNextAgentLanes
import CmuxNextAgentPane
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextOnboarding
import Foundation

/// Opens a `DeepLink` for `link.open`, the one path every link takes (the
/// OS URL handler, the palette, `cmux link open`, MCP). It only navigates,
/// through the code a user's own jump runs: a tab through
/// `AppServices.revealTab`, a pane through `revealTab` on its selected tab,
/// a workspace through `windows.reveal(workspaceID:)` and
/// `WindowActivation`. It never runs a command, sends text or changes
/// state; the only things it creates are the agent tab for a session no tab
/// shows, as opening that session from history does, a closed tab a tab
/// link names, reopened from Recently Closed under its own id
/// (``DurableTabLink``), and a closed workspace a workspace link names,
/// reopened from Recently Closed (``DurableWorkspaceLink``). An agent link (`agent/<harness>/<session>`)
/// reveals a tab this app already shows that session in, else opens the acpmux chat it names as a
/// session link does (``openAgentLink(_:bare:_:asking:notFound:)``).
@MainActor
struct DeepLinkNavigator {
    let services: AppServices

    /// Shows `link`'s target.
    ///
    /// - Parameters:
    ///   - link: The parsed link.
    ///   - background: Bring the target forward without taking the key
    ///     window (Cmd held, or a run this client's user did not start).
    ///   - asking: A session link no tab shows asks before it opens a new tab (any page or app
    ///     can open the link). False only for the person's own click on an Agent Activity row,
    ///     which names the session itself.
    /// - Throws: `ActionFailure` when the target is closed, deleted or on a
    ///   machine that is not connected, or (nightly pane and tab links)
    ///   when only its workspace could be shown.
    func open(_ link: DeepLink, background: Bool, asking: Bool = true, beside: String? = nil) throws { // beside: the tab clicked in
        let intent: WindowActivation.Intent = background ? .bringForward : .raise
        switch link.target {
        case .tab(let id):
            // Open: show it. Closed: reopen it by its id, with the same id, and show it
            // (DurableTabLink, plans/cmux-next/durable-links-DESIGN.md).
            if services.revealTab(id, intent: intent) { return }
            DurableTabLink.open(id, intent: intent, services: services)
        case .pane(let id):
            guard let pane = services.pane(id: id) else { throw Self.gone }
            try reveal(pane, intent)
        case .workspace(let id):
            // Open: show it. Closed: reopen it from Recently Closed and show it
            // (DurableWorkspaceLink; a Chief reply links the workspaces it names, cmux#25572).
            let workspace = services.machines.daemons.workspace(resourceID: id)?.0
            guard let workspace else {
                let resolver = DurableWorkspaceLink(daemons: services.machines.daemons, reveal: { [services] key in
                    guard let window = services.windows.reveal(workspaceID: key)?.window else { return false }
                    services.showJumpWindow(window, intent)
                    return true
                }, refuse: { [services] in services.registry.refuse(RefusalStrings.linkTargetGone) })
                services.registry.track(Task { await resolver.open(id) })
                return
            }
            try reveal(workspace: workspace.id, intent)
        case .session(let id, let turn):
            try openSession(id, turn: turn, intent, asking: asking)
        case .chiefSession(let home, let session):
            // This app's Chief home only; its tab, else its chat as the subagent's sidebar row opens it (ChiefSidebar).
            guard ChiefSidebar.shared.openSubagentLink(session: session, chiefHost: "chief:" + home, registry: services.registry, besideTab: beside,
                                                       reveal: { services.revealTab($0, intent: intent) }) else { throw Self.gone }
        case .agent:
            try openAgentLink(link, intent, asking: asking)
        case .group(let id, let workspace):
            // The named workspace when this Mac shows it; else the group's record from cmux Cloud
            // (CloudGroupLink), whose first workspace open here is shown.
            if let workspace, let open = services.machines.daemons.workspace(resourceID: workspace)?.0 {
                try reveal(workspace: open.id, intent)
                return
            }
            CloudGroupLink.open(id, workspace: workspace, intent: intent, services: services)
        case .cloudSession(let team, let machine, let session, let kind):
            // A team's Cloud chat or workspace: its record from cmux Cloud, then this Mac's tab or the
            // shared relay's attach (CloudSessionLink).
            services.cloudTeam.openLink(team: team, machine: machine, session: session, kind: kind, intent: intent)
        case .legacyWorkspace(let key, let fallback):
            guard let workspace = legacyWorkspace(key, fallback: fallback) else { throw Self.gone }
            try reveal(workspace: workspace.id, intent)
        case .legacyPane(let key, _):
            try revealLegacyItem(in: key, fallback: nil, intent)
        case .legacySurface(let key, _, let fallbackWorkspace, _):
            try revealLegacyItem(in: key, fallback: fallbackWorkspace, intent)
        }
    }

    static var gone: ActionFailure { ActionFailure(message: RefusalStrings.linkTargetGone) }

    /// A pane opens on its selected tab; a pane with none shows its workspace.
    private func reveal(_ pane: PaneModel, _ intent: WindowActivation.Intent) throws {
        if let tab = selectedTab(of: pane), services.revealTab(tab, intent: intent) { return }
        guard let workspace = services.daemon(for: pane).store.workspace(containing: pane.handle) else { throw Self.gone }
        try reveal(workspace: workspace.id, intent)
    }

    /// The tab the pane shows: its controller's selection when a window
    /// shows it, else the daemon's default tab.
    private func selectedTab(of pane: PaneModel) -> String? {
        if let selected = services.paneController(for: pane)?.stripModel.selectedID { return selected.rawValue }
        guard !pane.tabs.isEmpty else { return nil }
        return pane.tabs[min(max(pane.defaultTabIndex, 0), pane.tabs.count - 1)].id
    }

    /// The palette workspace switcher's path: the window that lists the
    /// workspace shows it, and comes forward. Refused when no window could
    /// show it, never a silent success.
    private func reveal(workspace id: String, _ intent: WindowActivation.Intent) throws {
        guard let window = services.windows.reveal(workspaceID: id), let nsWindow = window.window else { throw Self.gone }
        services.showJumpWindow(nsWindow, intent)
    }

    /// Selects the tab that shows the session, else (after the person's Open, `SessionLinkGate`)
    /// opens it in a new agent tab in the focused pane. A session acpmux does not have is refused
    /// with no question. Then the page scrolls to the turn, a page not loaded yet once its row renders.
    private func openSession(_ id: String, turn: String?, _ intent: WindowActivation.Intent, asking: Bool) throws {
        let tabs = services.agentTabs
        let reveal = { @MainActor () -> Bool in
            guard let shown = tabs.tab(showing: id), services.revealTab(shown, intent: intent) else { return false }
            if let turn { tabs.revealTurn(turn, in: shown) }
            return true
        }
        if reveal() { return }
        guard let pane = services.windows.active?.focusedPane else { throw ActionFailure(message: MiscHandlerStrings.noPane) }
        // The store commits the tab first; the turn waits for its page. A pane that left its
        // window while the question was up opens nothing.
        let openNew: @MainActor () -> Bool = { [weak pane] in
            guard let pane, pane.view.window != nil else { return false }
            pane.openAgentSession(id) { key in if let turn { tabs.revealTurn(turn, in: key) } }
            return true
        }
        guard asking else { _ = openNew(); return }
        // The question, and a refusal, show in the window of the pane the tab would open in.
        let window = pane.view.window
        let hud = services.refusalHUD
        let outcome = services.sessionLinks.open(id, in: window, reveal: reveal, openNew: openNew)
        Task { if await outcome.value == .refused { hud.show(Self.gone.message, in: window) } }
    }

    /// A chat the person just made here (a landed fork): its tab, else a new one, no question.
    func openLanded(_ id: String) throws { try openSession(id, turn: nil, .raise, asking: false) }

    /// An agent link (`agent/<harness>/<session>`, or its cmux.com form clicked in the app) opens the
    /// chat inside the app (Leo, 2026-11-03: "we need to be able to link WITHIN THE APP"): a tab that
    /// shows the session already (the chat that adopted it, else the terminal running it, hq#2555),
    /// else the acpmux chat the link names (`_acpmux/resolve` reads the link; it lists only this
    /// Mac's and its peers' chats, the reader's own), opened as a session link opens one. A link's
    /// `message=<id>` then scrolls that message into view (schemas/deeplinks/agent-link.json).
    /// `notFound` runs when acpmux lists no such chat (nil: the refusal shows, "not available to you" for an `aid-` id).
    /// `bare`: a harness session id, or a footer's opaque `aid-` id, to resolve instead (a cmux.com link with no harness).
    func openAgentLink(_ link: DeepLink?, bare: String? = nil, _ intent: WindowActivation.Intent, asking: Bool,
                       notFound: (@MainActor () -> Void)? = nil) throws {
        guard AgentPaneTunables.agentLinks.value else { throw ActionFailure(message: RefusalStrings.agentLinksOff) }
        let turn = link?.message.map(AgentTabStore.messageReveal)
        if case .agent(let harness, let session) = link?.target,
           let shown = services.revealedAgentSessionTab(harness: harness, session: session, intent: intent) {
            if let turn, shown.adopted { services.agentTabs.revealTurn(turn, in: shown.tab) }
            return
        }
        let (hud, window) = (services.refusalHUD, services.windows.active?.window)
        let missing = notFound ?? { hud.show(bare.map(DeepLink.isAgentReference) == true ? RefusalStrings.agentReferenceUnavailable : Self.gone.message, in: window) }
        guard let socket = AgentLaneStore.shared.socketPath, let query = link?.url(scheme: DeepLink.chiefScheme)?.absoluteString ?? bare else { return missing() }
        // task-owner: one resolve, then one open.
        Task { @MainActor in
            guard let id = try? await AcpmuxSessionPage(socketPath: socket).linked(query) else { return missing() }
            do { try openSession(id, turn: turn, intent, asking: asking) } catch { hud.show((error as? ActionFailure)?.message ?? Self.gone.message, in: window) }
        }
    }

    /// Nightly's durable workspace UUID is `WorkspaceModel.id` (the
    /// lowercase workspace key); the `stable_workspace_id` fallback is tried next.
    private func legacyWorkspace(_ key: UUID, fallback: UUID?) -> WorkspaceModel? {
        for candidate in [key, fallback].compactMap({ $0 }) {
            if let workspace = services.workspace(id: candidate.uuidString.lowercased()) { return workspace }
        }
        return nil
    }

    /// Nightly pane and surface UUIDs have no counterpart here: the
    /// workspace opens and the refusal says the item itself wasn't found.
    private func revealLegacyItem(in key: UUID, fallback: UUID?, _ intent: WindowActivation.Intent) throws {
        guard let workspace = legacyWorkspace(key, fallback: fallback) else { throw Self.gone }
        try reveal(workspace: workspace.id, intent)
        throw ActionFailure(message: RefusalStrings.linkItemNotFound)
    }
}
