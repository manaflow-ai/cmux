import CmuxNextActions
import CmuxNextAgentActivity
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextSettings
import CmuxNextWakeups

/// Where a new tab the user opens goes (cx-d0d.58). Cmd-T and the other new-tab keys follow `tabs.newTabPosition`: right
/// after the selected tab by default (Lawrence 2026-10-20), else at the end or the start (after the pinned tabs); the strip's
/// + `tabs.newTabButtonPosition` (the end). New Tab After Current Tab, at Start, at End and the tab menu's New Tab to the Right
/// name their place whatever the setting says. The tab is made at the end, then moves into its slot (`TabMoves.move`,
/// optimistic) once its pane lists it. A tab made in another pane (the docked chat's strip) stays where it lands. What a
/// New Tab page turns into takes the page's slot.
@MainActor
enum NewTabSlot {
    /// How long the move waits for the pane to list the new tab.
    static let listLimit: Duration = .seconds(10)

    /// A slot other than the end (the end is nil: the daemon appends).
    enum Target: Equatable {
        /// Right after this tab, after its tab group; `joins`: in its group (a duplicate, as Chrome's).
        case after(TabModel, joins: Bool = false)
        /// First after the pinned tabs of the pane this tab is in.
        case start(TabModel)

        var joins: TabModel? { if case .after(let tab, true) = self { tab } else { nil } } // whose group the new tab joins
        /// The tab that names the pane.
        var anchor: TabModel { switch self { case .after(let tab, _), .start(let tab): tab } }

        static func == (lhs: Target, rhs: Target) -> Bool {
            switch (lhs, rhs) { case (.after(let a, let x), .after(let b, let y)): return a === b && x == y; case (.start(let a), .start(let b)): return a === b; default: return false }
        }
    }

    /// Where a new tab goes, nil for the end. `explicit` (the position actions, New Tab to the Right) wins for anyone;
    /// otherwise a person's Cmd-T or + follows `setting` (unset is ``NewTabPosition/fallback``) and a script's `tab new`
    /// appends. `current` is the selected or named tab, `pane` the pane's tabs (for the start with no current tab).
    static func target(current: TabModel?, pane: [TabModel], explicit: NewTabPosition?, user: Bool, setting: NewTabPosition?) -> Target? {
        switch explicit ?? (user ? setting ?? NewTabPosition.fallback : .end) {
        case .end: nil
        case .afterCurrent: current.map { .after($0) }
        case .start: (current ?? pane.first).map(Target.start)
        }
    }

    /// The same slot, for a new tab in `controller`'s pane. A person's new tab keeps `current`, the tab the pane shows, as its opener (close-focus.md): right after it, as a link's tab; else the quick look-up.
    static func target(current: TabModel?, in controller: PaneController?, pane: [TabModel], explicit: NewTabPosition?, user: Bool, setting: NewTabPosition?) -> Target? {
        let slot = target(current: current, pane: pane, explicit: explicit, user: user, setting: setting)
        if user, let current, let controller, ActionRunScope.viewChangeAllowed() { controller.state?.selection.closeRule.expect(in: controller.paneKey, opener: current.id, listed: pane.map(\.id), quick: slot.map { if case .after = $0 { false } else { true } } ?? true) }
        return slot
    }

    /// `then` for a new tab's surface that first moves the tab right after `anchor` (into its group when `joins`).
    static func placing(after anchor: TabModel?, joins: Bool = false, services: AppServices,
                        then: (@MainActor (SurfaceID) -> Void)?) -> (@MainActor (SurfaceID) -> Void)? {
        placing(anchor.map { .after($0, joins: joins) }, services: services, then: then)
    }

    /// Same for a tab named by its id (agent tabs and the New Tab page).
    static func placing(after anchor: TabModel?, joins: Bool = false, services: AppServices,
                        then: (@MainActor (String) -> Void)?) -> (@MainActor (String) -> Void)? {
        placing(anchor.map { .after($0, joins: joins) }, services: services, then: then)
    }

    /// `then` for a new tab's surface that first moves the tab into `target`'s slot.
    static func placing(_ target: Target?, services: AppServices,
                        then: (@MainActor (SurfaceID) -> Void)?) -> (@MainActor (SurfaceID) -> Void)? {
        guard let target else { return then }
        let pane = home(of: target.anchor, services)
        let open = pane.flatMap { begin(target, in: $0, services: services) }, turn = reserve(pane, services: services) // shown in its slot at once
        return { [weak pane] surface in
            if let pane { NewTabSuccession.made(surface, in: pane, by: open) }
            then?(surface)
            place(in: { home(of: target.anchor, services) ?? pane }, turn: turn, services: services, find: { $0.tabs.first { $0.surface == surface } }, gone: { $0.closedLately(surface) }, closing: { $0.closePending(surface) }, joins: target.joins) { slot(for: target, in: $0, pane: pane, open: open, services: services) }
        }
    }

    /// Same for a tab named by its id (agent tabs and the New Tab page).
    static func placing(_ target: Target?, services: AppServices,
                        then: (@MainActor (String) -> Void)?) -> (@MainActor (String) -> Void)? {
        guard let target else { return then }
        let pane = home(of: target.anchor, services)
        let open = pane.flatMap { begin(target, in: $0, services: services) }, turn = reserve(pane, services: services) // shown in its slot at once
        return { [weak pane] key in
            then?(key)
            place(in: { home(of: target.anchor, services) ?? pane }, turn: turn, services: services, find: { pane in pane.tabs.first { $0.id == key || $0.snapshot.tabResourceID?.rawValue == key } }, gone: { $0.closedLately(key) }, closing: { $0.closePending(key) }, joins: target.joins) {
                slot(for: target, in: $0, pane: pane, open: open, services: services)
            }
        }
    }

    @discardableResult
    private static func begin(_ target: Target, in pane: PaneModel, services: AppServices) -> DemandTimer? {
        switch target {
        case .after(let anchor, let joins): NewTabSuccession.begin(after: anchor.id, joining: joins && anchor.tabGroup != nil, in: pane, services: services)
        case .start: NewTabSuccession.begin(after: nil, in: pane, services: services)
        }
    }

    /// `then` for the terminal or browser a New Tab page turns into: it takes the page's slot, so a page opened after the
    /// current tab stays there. The page's left neighbour is read now, as the page closes meanwhile.
    static func placing(replacing page: String, onMachine machineID: String, services: AppServices,
                        then: (@MainActor (SurfaceID) -> Void)?) -> (@MainActor (SurfaceID) -> Void)? {
        replacing(page, onMachine: machineID, services: services, then: then, made: { NewTabSuccession.made($0, in: $1, by: $2) },
                  find: { surface, pane in pane.tabs.first { $0.surface == surface } }, gone: { $1.closedLately($0) }, closing: { $1.closePending($0) })
    }

    /// Same for a tab named by its id (an agent chat that takes its terminal's place): the strip finds its stand-in by
    /// the selection it takes (`NewTabSuccession.order`), so `made` names nothing.
    static func placing(replacing old: String, onMachine machineID: String, services: AppServices, hold: Hold? = nil,
                        then: (@MainActor (String) -> Void)?) -> (@MainActor (String) -> Void)? {
        replacing(old, onMachine: machineID, services: services, hold: hold, then: then, made: { _, _, _ in },
                  find: { key, pane in pane.tabs.first { $0.id == key || $0.snapshot.tabResourceID?.rawValue == key } }, gone: { $1.closedLately($0) }, closing: { $1.closePending($0) })
    }

    /// `then` for the tab that takes tab `old`'s slot, named by `Key` (`find`s it in the pane; `made` tells the pane's
    /// open which tab it is).
    private static func replacing<Key: Sendable>(_ old: String, onMachine machineID: String, services: AppServices, hold: Hold? = nil, then: (@MainActor (Key) -> Void)?,
                                                 made: @escaping @MainActor (Key, PaneModel, DemandTimer?) -> Void, find: @escaping @MainActor (Key, PaneModel) -> TabModel?,
                                                 gone: @escaping @MainActor (Key, DaemonStore) -> Bool, closing: @escaping @MainActor (Key, DaemonStore) -> Bool) -> (@MainActor (Key) -> Void)? {
        guard let located = services.locateTab(old, onMachine: machineID), case let (tab, pane) = located, let index = pane.tabs.firstIndex(where: { $0 === tab }) else { return then }
        // Shown in the old tab's slot from its first frame, whatever the daemon reports meanwhile.
        let open = NewTabSuccession.begin(replacing: old, keeps: hold?.limit ?? NewTabSuccession.orderLimit, in: pane, services: services)
        hold?.ends = { [weak pane, weak services] in if let pane, let services { NewTabSuccession.end(open, in: pane, services: services) } }
        let then: @MainActor (Key) -> Void = { key in
            made(key, pane, open)
            then?(key)
        }
        guard index + 1 < pane.tabs.count else { return then } // the last tab: the new one appends beside it
        let before = index > 0 ? pane.tabs[index - 1] : nil, turn = reserve(pane, services: services)
        return { key in
            then(key)
            place(in: { [weak pane] in pane }, turn: turn, services: services, find: { find(key, $0) }, gone: { gone(key, $0) }, closing: { closing(key, $0) }) { [weak pane] others in
                guard let before else { return others.prefix { $0.pinned }.count }
                return others.firstIndex { $0 === before }.map { $0 + 1 } ?? pane.flatMap { NewTabSuccession.rebasedSlot(in: $0, by: open, among: others) }
            }
        }
    }

    /// Keeps the replaced tab out of the strip until it closes (the new tab in its cell), up to `limit`, not only for the
    /// daemon's order to agree: a terminal whose chat takes its agent over first closes seconds after that chat's tab
    /// opens, and it came back beside the chat until then. `release()` shows it again when it stays after all.
    @MainActor final class Hold {
        let limit: Duration
        fileprivate var ends: (@MainActor () -> Void)?
        init(limit: Duration) { self.limit = limit }
        func release() { ends?(); ends = nil }
    }

    /// The pane `tab` is in, on any machine (surface ids are per daemon, so a new tab is looked for in this pane only).
    private static func home(of tab: TabModel, _ services: AppServices) -> PaneModel? { services.locateTab(model: tab)?.1 }

    /// `pane`'s next new tab's move, its turn taken at the press: press order however late the reply (`a b 2 1 c`); a dropped callback releases it (`WorkTurn`).
    static func reserve(_ pane: PaneModel?, services: AppServices) -> WorkTurn<ActionWorkFailure?>? { pane.flatMap { services.paneController(for: $0) }?.placements.next(limit: listLimit, owner: "NewTabSlot.answer", passing: nil) }
    /// Moves the tab `find` returns from `pane` to the final index `index` gives (from the pane's other tabs) once the pane
    /// lists it (or is `gone`: closed first; `closing`: a close of it is not settled, so it can come back), after the pane's previous new tab's move (`turn`; a Cmd-T burst's second read its slot too early: `a b 1 c 2`).
    private static func place(in pane: @escaping @MainActor () -> PaneModel?, turn: WorkTurn<ActionWorkFailure?>?, services: AppServices,
                              find: @escaping @MainActor (PaneModel) -> TabModel?, gone: @escaping @MainActor (DaemonStore) -> Bool, closing: @escaping @MainActor (DaemonStore) -> Bool, joins: TabModel? = nil, index: @escaping @MainActor ([TabModel]) -> Int?) {
        let locate = { @MainActor () -> (TabModel, PaneModel)? in pane().flatMap { pane in find(pane).map { ($0, pane) } } }, earlier = turn?.earlier
        let placement: ActionWork = Task { @MainActor in
            let listed: @MainActor @Sendable () -> Bool = { locate() != nil || pane().map { gone(services.daemon(for: $0).store) } == true } // a tab whose close settled first never lists
            // The list wait, then the earlier move (its own list wait, then its move's reply). A tab that a close hid meanwhile, with the close not settled, can come back: the line waits for it again.
            let line = pane().flatMap { services.paneController(for: $0) }?.placements ?? WorkLine() // a pane with no controller has no line of moves: an empty line gives the same waits, and no one reads its count
            let found = await line.waitForTarget(after: earlier, listed: listed, mayReturn: { pane().map { closing(services.daemon(for: $0).store) } == true }, limit: listLimit, owner: "NewTabSlot.listed")
            // A duplicate joins its original's group right after it, in one write that also puts it there.
            if found, let joins, case let (tab, pane)? = locate(), let joined = await TabGroupWrites.join(tab, beside: joins, in: pane, daemon: services.daemon(for: pane)) {
                if !joined { services.paneController(for: pane)?.resyncStrip() }
                return nil
            }
            guard found, let located = locate(), case let (tab, pane) = located, let final = index(pane.tabs.filter { $0 !== tab }),
                  pane.tabs.firstIndex(where: { $0 === tab }) != final else { return nil }
            await withCheckedContinuation { landed in TabMoves.move(tab, to: pane, index: final, services: services) { _ in landed.resume() } }
            return nil
        }
        turn?.fill(placement)
        services.registry.track(placement)
    }

    /// The final index for `target` among `others` (the pane's tabs but the new one); an after-anchor that was a stand-in
    /// (Cmd-T on a new tab not answered yet) is the daemon's tab it became; when it left, where `pane`'s `open` re-anchored
    /// the tab (``NewTabSuccession/rebasedSlot(in:by:among:)``), else nil. The start is right after the pinned tabs.
    static func slot(for target: Target, in others: [TabModel], pane: PaneModel? = nil, open: DemandTimer? = nil, services: AppServices? = nil) -> Int? {
        switch target {
        case .after(let anchor, _): TabGroupWrites.slot(after: anchor, in: others) ?? pane.flatMap { pane in services?.daemon(for: pane).store.creations.replacement(ofStandIn: anchor.id, in: pane)
            .flatMap { TabGroupWrites.slot(after: $0, in: others) } ?? NewTabSuccession.rebasedSlot(in: pane, by: open, among: others) }
        case .start: others.prefix { $0.pinned }.count
        }
    }
}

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
            let origin = pane, registry = services.registry, ledger = services.cache.agentMarks.agentTabGroups
            let work: ActionWork = Task {
                await place(surface, of: owner, from: origin, leavesPane: leaves, daemon: daemon, ledger: ledger, after: turn?.earlier,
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
