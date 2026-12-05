import CmuxNextActions
import CmuxNextAgentActivity
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextSettings
import CmuxNextWakeups
import Foundation

/// The tabs an agent opens in a pane join one tab group for that agent in that pane, named for the agent, with
/// the agent's mark (Lawrence 2026-12-04, CMUX-2251: "marking agent tabs in a group in a pane would be HUGE").
/// With several agents at work, each agent's pages stand together under its own chip instead of mixing with the
/// person's tabs, and a collapse puts them all away at once.
///
/// - Only a tab an agent's run made joins (`ActionInvocation.isScripted` with the caller's agent session or
///   terminal): a tab the person opens never does, and one the person drags out of the group stays out.
/// - One group per agent and pane: the first tab makes it, the next join it at its end. A group the person
///   ungrouped, closed or moved away is not used again; the next tab makes a new one.
/// - `tabs.agentTabGroups` (on by default) turns it off.
@MainActor
enum AgentTabGroups {
    /// Who opened a tab: an agent session (acpmux) or, for an agent with no session id, the terminal it runs in.
    struct Owner: Hashable {
        let key: String
        /// The agent session, when the caller named one (its lane titles the group).
        let session: String?
        /// The calling terminal, when the caller named one.
        let terminal: String?
    }

    /// One agent's group in one pane, by the pane's daemon id (`PaneModel.id`, unique on its daemon) and that daemon:
    /// two machines can both have `pane:1` and terminal `1`.
    private struct Slot: Hashable {
        let daemon: ObjectIdentifier
        let owner: String
        let pane: String
    }

    /// The group each owner's tabs went into, per pane. Kept while cmux runs: after a relaunch an agent's next tab
    /// starts a new group.
    private static var groups: [Slot: CmuxNextDaemon.TabGroupID] = [:]
    /// The join or creation still under way for a slot: the next tab of the same agent waits for it, so two
    /// tabs opened at once make one group, not two.
    private static var pending: [Slot: Task<Void, Never>] = [:]
    /// How long a new tab is waited for in its pane before it is left as it is.
    static let listLimit: Duration = .seconds(10)
    /// The symbol a group the agent made wears (`tab-group-icon-v1`), so the chip reads as the agent's at a glance.
    static let groupIcon = "sparkles"
    /// The color of an agent's group: gray, never an accent.
    static let groupColor = "grey"
    /// A group name longer than this is cut, so a long chat title does not take the strip.
    static let nameLimit = 32

    /// The owner of a tab `invocation` opens, or nil when the run is the person's own or names no agent.
    static func owner(of invocation: ActionInvocation) -> Owner? {
        guard invocation.isScripted, !invocation.callerHomeChat else { return nil }
        if let session = invocation.callerAgentSession, !session.isEmpty {
            return Owner(key: "session:\(session)", session: session, terminal: invocation.callerTerminal)
        }
        if let terminal = invocation.callerTerminal, !terminal.isEmpty {
            return Owner(key: "terminal:\(terminal)", session: nil, terminal: terminal)
        }
        return nil
    }

    /// `then` for an agent's new tab opened from `pane`: runs `then` first, then puts the tab into its agent's
    /// group once its pane lists it and the pane's earlier tab moves (`NewTabSlot`) are done. Nil `owner` or the
    /// setting off returns `then` as it is.
    ///
    /// - Parameters:
    ///   - owner: The agent that opens the tab (``owner(of:)``).
    ///   - pane: The pane the tab is asked for in. A tab moved into a new column beside it (`leavesPane`) is grouped
    ///     in that column once it is there.
    ///   - leavesPane: The tab moves to another pane after it is made (an agent's new column).
    ///   - services: The app's services.
    ///   - then: The rest of the tab's creation callback.
    static func grouping(_ owner: Owner?, pane: PaneModel, leavesPane: Bool, services: AppServices,
                         then: (@MainActor (SurfaceID) -> Void)?) -> (@MainActor (SurfaceID) -> Void)? {
        guard let owner, services.settings?.snapshot.agentTabGroups ?? AgentTabGroupsSetting.fallback else { return then }
        let daemon = services.daemon(for: pane)
        guard daemon.supports(DaemonCapability.tabGroups.rawValue) else { return then }
        // Taken now, at the request: the tab's group join runs after the pane's earlier tab moves, its own included.
        let turn = NewTabSlot.reserve(pane, services: services)
        return { [weak pane] surface in
            then?(surface)
            let origin = pane
            let work: ActionWork = Task { @MainActor in
                await place(surface, of: owner, from: origin, leavesPane: leavesPane, daemon: daemon, after: turn?.earlier, services: services)
                return nil
            }
            turn?.fill(work)
            services.registry.track(work)
        }
    }

    /// Waits for `surface` in its pane (another pane when it `leavesPane`), then joins or makes its owner's group.
    private static func place(_ surface: SurfaceID, of owner: Owner, from origin: PaneModel?, leavesPane: Bool,
                              daemon: DaemonService, after earlier: Task<ActionWorkFailure?, Never>?, services: AppServices) async {
        let store = daemon.store
        let settled = { @MainActor @Sendable () -> Bool in
            guard let tab = store.tab(surface: surface), let pane = store.pane(holding: tab) else { return false }
            return !leavesPane || pane !== origin
        }
        if !settled() { await ObservationDeadline(owner: "AgentTabGroups.listed").until(settled, limit: listLimit) }
        _ = await earlier?.value
        guard let tab = store.tab(surface: surface), let pane = store.pane(holding: tab), !tab.pinned, tab.tabGroup == nil else { return }
        let slot = Slot(daemon: ObjectIdentifier(daemon), owner: owner.key, pane: pane.id)
        // One join or creation at a time per agent and pane: each waiter looks again after the one it waited for, so
        // two tabs that waited on the same one do not both run.
        while let running = pending[slot] { await running.value }
        let work = Task { @MainActor in await join(tab, pane: pane, slot: slot, owner: owner, daemon: daemon, services: services) }
        pending[slot] = work
        await work.value
        if pending[slot] == work { pending[slot] = nil }
    }

    /// Puts `tab` at the end of `slot`'s group when the pane still has it, else makes the group with `tab`.
    private static func join(_ tab: TabModel, pane: PaneModel, slot: Slot, owner: Owner, daemon: DaemonService,
                             services: AppServices) async {
        guard tab.tabGroup == nil, !tab.pinned, pane.tabs.contains(where: { $0 === tab }) else { return }
        let writes = TabGroupWrites(pane: pane, daemon: daemon)
        if let group = groups[slot], pane.tabGroups.contains(where: { $0.id == group }) {
            if await daemon.runGroupCommand("add-tabs-to-group", intent: nil, writes.add([tab], to: group)) { return }
            // Refused (the group just closed): a new one below.
        }
        groups[slot] = nil
        let name = groupName(for: owner, services: services)
        guard await daemon.runGroupCommand("create-tab-group", intent: nil, writes.create([tab], name: name, color: groupColor)) else { return }
        // The store lists the new group on its echo.
        let grouped = { @MainActor @Sendable () -> Bool in tab.tabGroup != nil }
        if !grouped() { await ObservationDeadline(owner: "AgentTabGroups.created").until(grouped, limit: listLimit) }
        guard let group = tab.tabGroup else { return }
        // Groups of panes that no longer list them are dropped, so the map holds only live groups.
        groups = groups.filter { entry in
            entry.key.daemon != slot.daemon || entry.key.pane != slot.pane || pane.tabGroups.contains { $0.id == entry.value }
        }
        groups[slot] = group
        // The symbol is not waited for: the pane's next new tabs (`NewTabSlot`) wait for this tab's join only.
        services.registry.track(Task { @MainActor in
            await mark(group, in: pane, daemon: daemon)
            return nil
        })
    }

    /// Gives a new agent group the agent's symbol, where the daemon keeps group icons.
    private static func mark(_ group: CmuxNextDaemon.TabGroupID, in pane: PaneModel, daemon: DaemonService) async {
        guard daemon.supports(DaemonCapability.tabGroupIcon.rawValue) else { return }
        let stateResources = daemon.store.servesStateResources && pane.resourceID != nil, icon = groupIcon
        _ = await daemon.runGroupCommand("update-tab-group", intent: nil) { connection, transaction in
            if stateResources { return try await connection.state.updateTabGroup(group.rawValue, icon: .set(icon)) }
            _ = try await connection.updateTabGroup(group, icon: .set(icon), transaction: transaction)
        }
    }

    /// The group's name: the agent's chat title (its acpmux lane), else the title of the terminal it runs in,
    /// else "Agent".
    static func groupName(for owner: Owner, services: AppServices) -> String {
        let lane = owner.session.flatMap { AgentLaneStore.shared.lane($0)?.title }
        let terminal = owner.terminal.flatMap { id in
            services.machines.daemons.lazy.compactMap { daemon in
                daemon.store.workspaces.lazy.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs)
                    .first { [$0.terminalID?.rawValue, $0.terminalResourceID?.rawValue].contains(id) }
            }.first?.titleText
        }
        return trimmed(lane) ?? trimmed(terminal) ?? AgentTabGroupStrings.fallbackName
    }

    /// `text` without surrounding blanks, cut to ``nameLimit`` characters with an ellipsis; nil when empty.
    static func trimmed(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text.count > nameLimit ? String(text.prefix(nameLimit - 1)) + "…" : text
    }
}

/// The words of agent tab groups. Keys live in Resources/AgentTabGroups.xcstrings.
enum AgentTabGroupStrings {
    /// The name of an agent's tab group when its chat and terminal have no title.
    static var fallbackName: String {
        String(localized: "agentTabGroups.fallbackName", defaultValue: "Agent", table: "AgentTabGroups", bundle: .module.inAppLanguage)
    }
}
