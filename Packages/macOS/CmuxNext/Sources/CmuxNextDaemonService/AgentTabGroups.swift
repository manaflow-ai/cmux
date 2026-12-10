public import CmuxNextActions
public import CmuxNextDaemon
import CmuxNextWakeups
import Foundation

/// The tabs an agent opens in a pane join one tab group for that agent in that pane, named for the agent, with
/// the agent's mark (Lawrence 2026-12-04, CMUX-2251: "marking agent tabs in a group in a pane would be HUGE").
/// With several agents at work, each agent's pages stand together under its own chip instead of mixing with the
/// person's tabs, and a collapse puts them all away at once.
///
/// - Only a tab an agent's run made joins (`ActionInvocation.isScripted` with the caller's agent session or
///   terminal): a tab the person opens never does, and one the person drags out of the group stays out.
/// - One group per agent, pane and machine: the first tab makes it, the next join it at its end. A group the
///   person ungrouped, closed or moved away is not used again; the next tab makes a new one.
/// - `tabs.agentTabGroups` (on by default) turns it off. The App opens the tab and calls
///   ``placing(_:of:from:leavesPane:daemon:ledger:after:daemons:laneTitle:track:)`` (`AgentTabGroups.grouping` in
///   `NewTabSlot.swift`).
@MainActor
public struct AgentTabGroups {
    public init() {}
    /// Who opened a tab: an agent session (acpmux) or, for an agent with no session id, the terminal it runs in.
    public struct Owner: Hashable, Sendable {
        public let key: String
        /// The agent session, when the caller named one (its lane titles the group).
        public let session: String?
        /// The calling terminal, when the caller named one.
        public let terminal: String?
    }

    /// One agent's group in one pane of one machine: two machines can both have `pane:1` and terminal `1`.
    fileprivate nonisolated struct Slot: Hashable {
        let machine: String
        let owner: String
        let pane: String
    }
    /// How long a new tab is waited for in its pane before it is left as it is.
    public static let listLimit: Duration = .seconds(10)
    /// How long a tab bound for a new column is waited for there before it is grouped where it is.
    static let moveLimit: Duration = .seconds(2)
    /// The symbol a group the agent made wears (`tab-group-icon-v1`), so the chip reads as the agent's at a glance.
    static let groupIcon = "sparkles"
    /// The color of an agent's group: gray, never an accent.
    static let groupColor = "grey"
    /// A group name longer than this is cut, so a long chat title does not take the strip.
    static let nameLimit = 32

    /// The owner of a tab `invocation` opens, or nil when the run is the person's own or names no agent.
    public static func owner(of invocation: ActionInvocation) -> Owner? {
        guard invocation.isScripted, !invocation.callerHomeChat else { return nil }
        if let session = invocation.callerAgentSession, !session.isEmpty {
            return Owner(key: "session:\(session)", session: session, terminal: invocation.callerTerminal)
        }
        if let terminal = invocation.callerTerminal, !terminal.isEmpty {
            return Owner(key: "terminal:\(terminal)", session: nil, terminal: terminal)
        }
        return nil
    }

    /// Waits for `surface` in its pane (another pane when it `leavesPane`) and for the pane's earlier tab moves
    /// (`earlier`), then joins or makes its owner's group.
    ///
    /// - Parameters:
    ///   - name: The group's name when this tab makes it (the agent's chat or terminal title, ``trimmed(_:)``).
    ///   - track: Keeps work that outlives this call (the group's symbol) in the app's registry.
    public static func place(_ surface: SurfaceID, of owner: Owner, from origin: PaneModel?, leavesPane: Bool,
                             daemon: DaemonService, ledger: AgentTabGroupLedger, after earlier: ActionWork?,
                             name: @escaping @MainActor () -> String?, track: @escaping @MainActor (ActionWork) -> Void) async {
        let store = daemon.store
        let listed = { @MainActor @Sendable () -> Bool in store.tab(surface: surface).flatMap { store.pane(holding: $0) } != nil }
        if !listed() { await ObservationDeadline(owner: "AgentTabGroups.listed").until(listed, limit: listLimit) }
        _ = await earlier?.value
        // A tab bound for a new column is grouped there once it moved; one that stays (a lone chat docked) is grouped
        // where it is after `moveLimit`.
        let moved = { @MainActor @Sendable () -> Bool in store.tab(surface: surface).flatMap { store.pane(holding: $0) } !== origin }
        if leavesPane, !moved() { await ObservationDeadline(owner: "AgentTabGroups.moved").until(moved, limit: moveLimit) }
        guard let tab = store.tab(surface: surface), let pane = store.pane(holding: tab), !tab.pinned, tab.tabGroup == nil else { return }
        let slot = Slot(machine: daemon.machineID, owner: owner.key, pane: pane.id)
        // One join or creation at a time per agent and pane: each waiter looks again after the one it waited for, so
        // two tabs that waited on the same one do not both run.
        // A finished one still listed is taken off here: its own caller clears it only when it resumes, and waiting on a
        // finished task again would not let that caller run.
        while let running = ledger.pending[slot] {
            await running.value
            if ledger.pending[slot] == running { ledger.pending[slot] = nil }
        }
        let work = Task { await join(tab, pane: pane, slot: slot, daemon: daemon, ledger: ledger, name: name, track: track) }
        ledger.pending[slot] = work
        await work.value
        if ledger.pending[slot] == work { ledger.pending[slot] = nil }
    }

    /// ``place(_:of:from:leavesPane:daemon:ledger:after:name:track:)`` as the app's work, named for the agent's chat
    /// (`laneTitle` of its session), else the terminal it runs in, looked up on `daemons` in order (the tab's own
    /// machine first: terminal ids are unique per machine only).
    public static func placing(_ surface: SurfaceID, of owner: Owner, from origin: PaneModel?, leavesPane: Bool,
                               daemon: DaemonService, ledger: AgentTabGroupLedger, after earlier: ActionWork?,
                               daemons: @escaping @MainActor () -> [DaemonService], laneTitle: @escaping @MainActor (String) -> String?,
                               track: @escaping @MainActor (ActionWork) -> Void) -> ActionWork {
        Task {
            await place(surface, of: owner, from: origin, leavesPane: leavesPane, daemon: daemon, ledger: ledger, after: earlier,
                        name: { groupName(for: owner, daemons: daemons(), laneTitle: laneTitle) }, track: track)
            return nil
        }
    }

    /// A tab `opener` opened (a link or a pop-up tab) joins `opener`'s group when it is an agent's, as a grouped tab's
    /// link tabs join its group in Chrome. Nil when the opener is in none of the agents' groups on `daemon`.
    public static func joiningOpener(_ child: SurfaceID, of opener: TabModel, daemon: DaemonService, ledger: AgentTabGroupLedger,
                                     track: @escaping @MainActor (ActionWork) -> Void) -> ActionWork? {
        guard let group = opener.tabGroup,
              let slot = ledger.groups.first(where: { $0.key.machine == daemon.machineID && $0.value == group })?.key else { return nil }
        // Placed in another pane (a new column), the tab starts its agent's group there, under the same name.
        let name = daemon.store.pane(holding: opener)?.tabGroups.first { $0.id == group }?.name
        return Task {
            await place(child, of: Owner(key: slot.owner, session: nil, terminal: nil), from: nil, leavesPane: false, daemon: daemon,
                        ledger: ledger, after: nil, name: { name }, track: track)
            return nil
        }
    }

    /// The agent's chat title, else the title of the terminal it runs in on the first of `daemons` that has it.
    static func groupName(for owner: Owner, daemons: [DaemonService], laneTitle: (String) -> String?) -> String? {
        let terminal = owner.terminal.flatMap { id in
            daemons.lazy.compactMap { daemon in
                daemon.store.workspaces.lazy.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs)
                    .first { [$0.terminalID?.rawValue, $0.terminalResourceID?.rawValue].contains(id) }
            }.first?.titleText
        }
        return trimmed(owner.session.flatMap(laneTitle)) ?? trimmed(terminal)
    }

    /// Puts `tab` at the end of `slot`'s group when the pane still has it, else makes the group with `tab`.
    private static func join(_ tab: TabModel, pane: PaneModel, slot: Slot, daemon: DaemonService, ledger: AgentTabGroupLedger,
                             name: @MainActor () -> String?, track: @MainActor (ActionWork) -> Void) async {
        guard tab.tabGroup == nil, !tab.pinned, pane.tabs.contains(where: { $0 === tab }) else { return }
        let writes = TabGroupWrites(pane: pane, daemon: daemon)
        if let group = ledger.groups[slot], pane.tabGroups.contains(where: { $0.id == group }) {
            if await daemon.runGroupCommand("add-tabs-to-group", intent: nil, writes.add([tab], to: group)) { return }
            // Refused (the group just closed): a new one below.
        }
        ledger.groups[slot] = nil
        let title = name() ?? AgentTabGroupStrings.fallbackName
        guard await daemon.runGroupCommand("create-tab-group", intent: nil, writes.create([tab], name: title, color: groupColor)) else { return }
        // The store lists the new group on its echo.
        let grouped = { @MainActor @Sendable () -> Bool in tab.tabGroup != nil }
        if !grouped() { await ObservationDeadline(owner: "AgentTabGroups.created").until(grouped, limit: listLimit) }
        guard let group = tab.tabGroup else { return }
        // Groups this pane no longer lists are dropped, so the map holds only live groups.
        ledger.groups = ledger.groups.filter { entry in
            entry.key.machine != slot.machine || entry.key.pane != slot.pane || pane.tabGroups.contains { $0.id == entry.value }
        }
        ledger.groups[slot] = group
        // The symbol is not waited for: the pane's next new tabs (`NewTabSlot`) wait for this tab's join only.
        track(Task {
            await mark(group, in: pane, daemon: daemon)
            return nil
        })
    }

    /// Gives a new agent group the agent's symbol, where the daemon keeps group icons.
    private static func mark(_ group: TabGroupID, in pane: PaneModel, daemon: DaemonService) async {
        guard daemon.supports(DaemonCapability.tabGroupIcon.rawValue) else { return }
        let stateResources = daemon.store.servesStateResources && pane.resourceID != nil, icon = groupIcon
        _ = await daemon.runGroupCommand("update-tab-group", intent: nil) { connection, transaction in
            if stateResources { return try await connection.state.updateTabGroup(group.rawValue, icon: .set(icon)) }
            _ = try await connection.updateTabGroup(group, icon: .set(icon), transaction: transaction)
        }
    }

    /// `text` without surrounding blanks, cut to ``nameLimit`` characters with an ellipsis; nil when empty.
    public static func trimmed(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text.count > nameLimit ? String(text.prefix(nameLimit - 1)) + "…" : text
    }
}

/// The agent tab groups the app's tab content cache keeps (``TabAgentMarks/agentTabGroups``, ``AgentTabGroups``).
/// Kept while cmux runs: after a relaunch an agent's next tab starts a new group.
@MainActor
public final class AgentTabGroupLedger {
    /// The group each agent's tabs went into, per pane.
    fileprivate var groups: [AgentTabGroups.Slot: TabGroupID]
    /// The join or creation still under way for a slot: the next tab of the same agent waits for it, so two tabs
    /// opened at once make one group, not two.
    fileprivate var pending: [AgentTabGroups.Slot: Task<Void, Never>]

    /// Made where `TabAgentMarks` is, off the main actor too; it holds nothing yet.
    public nonisolated init() {
        groups = [:]
        pending = [:]
    }
}

/// The words of agent tab groups. Keys live in Resources/AgentTabGroups.xcstrings.
enum AgentTabGroupStrings {
    /// The name of an agent's tab group when its chat and terminal have no title.
    static var fallbackName: String {
        String(localized: "agentTabGroups.fallbackName", defaultValue: "Agent", table: "AgentTabGroups", bundle: .localizedModule)
    }
}
