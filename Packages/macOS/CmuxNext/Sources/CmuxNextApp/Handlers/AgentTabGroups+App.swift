import CmuxNextActions
import CmuxNextAgentActivity
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextSettings

/// The App's side of agent tab groups (``AgentTabGroups``, CMUX-2251): the setting, the pane's line of new-tab moves,
/// and the group's name from the agent's chat or terminal.
extension AgentTabGroups {
    /// `then` for an agent's new tab opened from `pane`: runs `then`, then puts the tab into its agent's group after
    /// the pane's earlier tab moves (`NewTabSlot`). The person's run, or the setting off, returns `then` as it is.
    static func grouping(_ invocation: ActionInvocation, pane: PaneModel, services: AppServices,
                         then: (@MainActor (SurfaceID) -> Void)?) -> (@MainActor (SurfaceID) -> Void)? {
        guard let owner = owner(of: invocation), services.settings?.snapshot.agentTabGroups ?? AgentTabGroupsSetting.fallback else { return then }
        let daemon = services.daemon(for: pane), leaves = invocation.newColumnBeside
        guard daemon.supports(DaemonCapability.tabGroups.rawValue) else { return then }
        let turn = NewTabSlot.reserve(pane, services: services) // taken at the request: after the pane's earlier moves
        return { [weak pane] surface in
            then?(surface)
            let origin = pane, registry = services.registry
            let work: ActionWork = Task { @MainActor in
                await place(surface, of: owner, from: origin, leavesPane: leaves, daemon: daemon, after: turn?.earlier,
                            name: { groupName(for: owner, on: daemon, services: services) }, track: { registry.track($0) })
                return nil
            }
            turn?.fill(work)
            registry.track(work)
        }
    }

    /// The agent's chat title (its acpmux lane), else the title of the terminal it runs in, on the tab's own machine
    /// first: terminal ids are unique per machine only.
    static func groupName(for owner: Owner, on daemon: DaemonService, services: AppServices) -> String? {
        let terminal = owner.terminal.flatMap { id in
            ([daemon] + services.machines.daemons.filter { $0 !== daemon }).lazy.compactMap { daemon in
                daemon.store.workspaces.lazy.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs)
                    .first { [$0.terminalID?.rawValue, $0.terminalResourceID?.rawValue].contains(id) }
            }.first?.titleText
        }
        return trimmed(owner.session.flatMap { AgentLaneStore.shared.lane($0)?.title }) ?? trimmed(terminal)
    }
}
