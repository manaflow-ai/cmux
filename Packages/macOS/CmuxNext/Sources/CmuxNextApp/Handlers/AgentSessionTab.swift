import CmuxNextActions
import CmuxNextAgentActivity
import CmuxNextAgentLanes
import CmuxNextAgentPane
import CmuxNextDaemon
import Foundation

/// `agent.openSessionTab` (`cmux agent open-tab SESSION`, MCP `app_agent_open_tab`): the agent
/// chat of an EXISTING acpmux session as a tab of a pane, so an agent puts a sub-session's chat in
/// front of the user without a new workspace (`agent.openSessionWorkspace` makes one). The pane is
/// the target's (a pane, or a tab's pane; any workspace, also one no window shows), else the
/// focused pane. The tab is a workspace store tab bound to the session (agent-session-tabs-v1), so
/// it is saved and restored like any tab; closing it only detaches from the session.
///
/// A session a live tab already shows gets no second tab; the run answers that tab (a dead binding opens anew). The rest is
/// ``AgentSessionTabPlan``: an id acpmux holds no session of is refused, the tab records its harness, a dead target is rebound. Only a run that may change the view (the
/// person's, or `focus: true`) selects and shows the tab; a script's run adds it and leaves the
/// person's view as it is. Arguments: `session` (required), `host` (`chief:<home id>`: the session
/// runs in this app's Chief home's acpmux; an acpmux peer's name such as `huge-blue`: its chat as
/// this Mac's acpmux mirrors it (`AgentPeerSession`); absent: this Mac's).
enum AgentSessionTab {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        registry.bind("agent.openSessionTab", run: { try open($0, context: context) })
    }

    private static func open(_ invocation: ActionInvocation, context: AppActionContext) throws {
        let services = context.services
        let (session, host): (String, String?)
        do { (session, host) = try services.agentLanes.tabSession(for: invocation, localHost: services.agentTabs.localHost, sessionRequired: MiscHandlerStrings.sessionRequired) } catch { throw ActionFailure(message: error.description) }
        guard services.agentTabs.canHostChat else { throw ActionFailure(message: MiscHandlerStrings.quickChatUnavailable) }
        let shows = invocation.allowsViewChange
        if let shown = liveTab(showing: session, host: host, services: services) { // its ids, and a failed reveal throws (ask-a0466e9c05)
            if shows, !services.revealTab(shown.tab.id) { throw ActionFailure(message: MiscHandlerStrings.sessionTabRevealFailed(shown.tab.resourceID?.rawValue ?? shown.tab.id)) }
            let answer = AgentSessionOpenAnswer.fields(session: session, tab: shown.tab, pane: shown.pane, workspace: services.daemon(for: shown.pane).store.workspace(containing: shown.pane.handle))
            return context.registry.track(result: Task { .success(answer) })
        }
        // A target that names nothing was refused by the lookup.
        guard let pane = context.daemonPane(invocation) else { return }
        let daemon = services.daemon(for: pane), key = (DaemonCommandScope.current?.nextDerivedUUID("agent-session-tab") ?? UUID()).uuidString.lowercased() // a repeated run: the same tab
        let target = context.explicitTarget(invocation, kinds: [.tab]) == nil ? nil : context.daemonTab(invocation)?.tab
        let environment = host == nil || host == services.agentTabs.localHost ? QuitAgents.environment(services) : nil
        let targetChat = target.map { tab in (session: services.agentTabs.session(of: tab.id, machine: daemon.machineID), isChat: tab.kind == .conversation, isLocal: services.agentTabs.record(for: services.agentTabs.tabKey(of: tab)).map { services.agentTabs.hostKind($0.record, listedHere: daemon.isLocal) == .local } ?? false) }
        // action-wait-allow: one read of this Mac's acpmux by exact id (AgentSessionTabPlan; a target is judged only when its chat is this Mac's), before the tab is made
        context.registry.track(result: Task { @MainActor in
            let plan = await AgentSessionTabPlan.make(session: session, target: targetChat, read: { await AgentSessionLookup.read($0, in: environment) })
            if let refusal = plan.refusal { return .failure(ActionWorkFailure(refusal: .notFound, reason: refusal)) }
            let pending: AgentTabPending
            do { pending = try services.agentTabs.open(in: pane.handle, of: daemon, session: session, linked: true, host: host, harness: plan.harness, idempotencyKey: key) } catch let refusal as AgentTabRefusal {
                return .failure(ActionWorkFailure(refusal: .unavailable, reason: refusal.message))
            } catch { return .failure(ActionWorkFailure("agent.openSessionTab", error)) }
            // A dead target's slot: the new tab takes it, then the dead tab closes.
            let place = target.flatMap { dead in plan.replacesTarget ? NewTabSlot.placing(replacing: dead.id, onMachine: daemon.machineID, services: services, then: { (_: String) in
                _ = services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: dead.id))) }) : nil }
            // The create reply can precede tab-added. Selection follows the stand-in to the daemon tab.
            let revealed = shows && services.revealTab(pending.key, onMachine: daemon.machineID)
            let workspace = daemon.store.location(of: pane)?.workspace
            // The run answers the new tab's ids (`cmux agents chat new`, #23026), as New Agent Chat's
            // script runs do, so the caller can find the chat it put there.
            do {
                let created = try await pending.value()
                place?(created.key)
                if shows, !revealed, !services.revealTab(created.key, onMachine: daemon.machineID) {
                    return .failure(ActionWorkFailure(refusal: .unavailable, reason: MiscHandlerStrings.sessionTabRevealFailed(created.key)))
                }
                daemon.logger.info("agent.openSessionTab: session \(session, privacy: .public) in tab \(created.key, privacy: .public)")
                return .success(AgentSessionOpenAnswer.fields(session: session, tab: daemon.store.tab(id: created.key), tabID: created.key, pane: pane, workspace: workspace,
                                                              harness: plan.harness, replaced: place == nil ? nil : target))
            } catch is CancellationError {
                return .success(["session": .string(session)]) // the person closed the tab first
            } catch {
                daemon.logger.error("agent.openSessionTab failed: \(String(describing: error), privacy: .public)")
                return .failure(ActionWorkFailure("agent.openSessionTab", error))
            }
        })
    }

    /// The tab showing `session` of `host` (in workspace `workspace`, by key or id) that is live: a store's tab in a pane
    /// of a listed workspace. A binding that resolves to none is passed over, so the chat opens again instead.
    static func liveTab(showing session: String, host: String?, services: AppServices, in workspace: String? = nil) -> (tab: TabModel, pane: PaneModel)? {
        var live: (tab: TabModel, pane: PaneModel)?
        _ = services.agentTabs.tab(showing: session, host: host, where: { key, machine in
            live = services.locateTab(key, onMachine: machine).flatMap { found in services.daemon(for: found.1).store.workspace(containing: found.1.handle).flatMap { AgentSessionOpenAnswer.holds($0, workspace) ? found : nil } }
            return live != nil
        })
        return live
    }
}
