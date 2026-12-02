import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextDaemon
import CmuxNextEngine
import Foundation

/// The actions whose page is the engine client's own: Show Agent Stats (its usage page) and the
/// agent setup rows (its Settings > Providers page, where agents are added from the registry,
/// signed in, checked, removed and given an icon). Each opens a new agent tab on that page in the
/// focused pane (``AgentPaneSeed/engineRoute``): the engine pane already has the UI, so the app
/// builds no second one.
enum EnginePageHandlers {
    static let usage = "/usage"
    static let providers = "/settings/providers"

    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        bindPage("stats.show", registry: registry, context: context) { _ in usage }
        for id: ActionID in ["palette.addHarness", "agent.harness.addFromRegistry", "agent.harness.restore"] {
            bindPage(id, registry: registry, context: context) { _ in providers }
        }
        // An agent named by `id` opens on its own card.
        for id: ActionID in ["agent.harness.remove", "agent.harness.setIcon"] {
            bindPage(id, registry: registry, context: context) { providersPage(instance: $0["id"]?.stringValue) }
        }
        // Check Agent… reads every agent's install and sign-in again, then shows them.
        bindPage("agent.harness.doctor", registry: registry, context: context, refresh: true) { providersPage(instance: $0["id"]?.stringValue) }
    }

    /// The providers page, on `instance`'s card when one is named.
    static func providersPage(instance: String?) -> String {
        guard let instance = instance?.trimmingCharacters(in: .whitespacesAndNewlines), !instance.isEmpty,
              let query = instance.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return providers }
        return "\(providers)?instanceId=\(query)"
    }

    private static func bindPage(_ id: ActionID, registry: ActionRegistry, context: AppActionContext, refresh: Bool = false,
                                 route: @escaping @MainActor (ActionInvocation) -> String) {
        registry.bindEffect(id) { invocation in
            let services = context.services, daemon = services.machines.local
            guard services.agentTabs.canHost(on: daemon), AgentTabPaneSource.engineHost?.engine != nil else {
                return .refused(EngineChatStrings.noEngine)
            }
            // The page is the whole action: a run that may not change the view (a script, another
            // agent) would only leave a hidden tab and report success.
            guard invocation.allowsViewChange else { return .refused(EngineChatStrings.pageNeedsWindow) }
            let path = route(invocation)
            // The tab shows once the store opened it (after a new workspace when none is open, and
            // after the providers refresh for Check Agent), as New Agent Chat's placement does; the
            // answer names it (`tab`, `pane`, `workspace`, `page`).
            return .applied(result: {
                if refresh, let chats = EngineChats.shared {
                    _ = try? await chats.call("server.refreshProviders", EngineEmptyPayload())
                }
                return await openPage(path, context: context, reveal: true)
            })
        }
    }

    /// Opens a new agent tab on `path` in the focused pane (a new workspace when none is open),
    /// shown when `reveal`, and answers the tab's ids. The page opens on `path` from its first load
    /// (the seed's route is the page URL, ``AgentPaneSource/enginePageURL(for:)``). Also the
    /// first-run Agents step's Sign In (``EngineAgentSignIns``).
    @MainActor static func openPage(_ path: String, context: AppActionContext, reveal: Bool) async
        -> Result<[String: ActionResultValue], ActionWorkFailure> {
        let services = context.services, daemon = services.machines.local
        if AgentChatPlacement.destination(on: daemon, services: services) == nil {
            _ = await services.windows.createWorkspace(on: daemon, into: context.activeWindow?.state.id)
        }
        guard let placement = AgentChatPlacement.destination(on: daemon, services: services) else {
            return .failure(ActionWorkFailure(RefusalStrings.agentTabCreateFailed))
        }
        var seed = AgentPaneSeed()
        seed.engineRoute = path
        do {
            let pending = try services.agentTabs.open(in: placement.pane.handle, of: daemon, seed: AgentPaneSeedSource(seed))
            let created = try await pending.value()
            // `action.run`'s `created` names the page's tab, as a New Tab's (the store's
            // new-conversation-tab request is not a creating request).
            DaemonCommandScope.current?.noteCreated([DaemonCreatedObject(.tab, created.surface.description)])
            if reveal {
                ActionRuns.reveal(created.surface, in: placement.pane, workspaceID: placement.workspace.id, context)
            }
            var result: [String: ActionResultValue] = [
                "tab": .string(created.key),
                "pane": .string(placement.pane.resourceID?.rawValue ?? placement.pane.id),
                "workspace": .string(placement.workspace.resourceID?.rawValue ?? placement.workspace.id),
                "page": .string(path),
            ]
            if let key = placement.workspace.key { result["workspace_key"] = .string(key.rawValue) }
            return .success(result)
        } catch let refusal as AgentTabRefusal {
            return .failure(ActionWorkFailure(refusal.message))
        } catch {
            daemon.logger.error("engine page tab failed: \(String(describing: error), privacy: .public)")
            return .failure(ActionWorkFailure(RefusalStrings.agentTabCreateFailed))
        }
    }
}
