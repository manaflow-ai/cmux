public import CmuxNextCompat
public import Observation

/// Observable holder of the app's `WindowRegistry`, so each window's sidebar
/// re-filters when membership changes. Owned by the app's `WindowManager`, the
/// only writer.
@Observable
public final class WindowRegistryStore {
    public private(set) var value = WindowRegistry()
    /// Membership of windows drawn from the daemon's launch snapshot before
    /// the live registry is restored (`LaunchSnapshotWindow`);
    /// cleared by the restore (`clearProvisional`). Observed one window at a time: a write of window A's
    /// entry notifies only the readers of A's (`members(of: A)`), and a clear of an entry already empty
    /// notifies nobody. A plain dictionary property was one observed value: the restore's clear cancelled every
    /// tracker that had read any window's members since launch, 2.4-2.6 s of main thread on the launch after an update
    /// (cmuxterm-hq#6338, stack 2).
    public let provisional = ObservedMap<String, [String]>()
    /// True from the launch window until the saved windows are restored
    /// from the live tree: meanwhile sidebars show their saved rows
    /// (`SidebarSeed`).
    public var isLaunching = false
    /// Each workspace's window kind, observed one workspace at a time: true while an incognito window lists it or it is
    /// discarded with a closed one, false while a normal window lists it, nil while no window does. A sidebar row reads
    /// its own workspace's entry, never `value`, so a workspace made, closed or moved elsewhere maps no other row again
    /// (TYPING UNDER LOAD F6: every row read the whole registry).
    public let incognitoByWorkspace = ObservedMap<String, Bool>()
    /// The close-selection rule's state for the workspaces of every window: who opened which, and the pick after a
    /// close (`WindowCloseSelection`). One instance for all windows: each relation is keyed by its window, and a window
    /// that lists a workspace as a guest answers for it as its owner does (`repairSelection`).
    @ObservationIgnored public let closeSelection = WindowCloseSelection()
    /// The window that lists each workspace (`WindowRegistry.owner(of:)`), observed one workspace at a time: nil while
    /// no window lists it. An observer of ONE workspace (its link places, its shown name) reads its own entry, never
    /// `value`: a read of `value` there made one workspace made or closed wake one observer per workspace of the
    /// session (WORKSPACE LIST 800: 826 workspaces named again per list change, about 100 ms of main thread).
    public let ownerByWorkspace = ObservedMap<String, String>()
    /// The window kind and owner last written to `incognitoByWorkspace` and `ownerByWorkspace` for each workspace they
    /// answer for. Plain, not observed: the next refresh compares against it, so an answer that did not change costs
    /// no read or write of an observed entry.
    @ObservationIgnored private var answered: [String: (incognito: Bool, owner: String?)] = [:]
    /// Windows that list no guests (shared spaces, `WindowManager.shareSpaces`) until they next enter a space outside a
    /// gather: those a Move Space to This Window took workspaces from and left open, and a window opened for moved
    /// content while it waits for a space of its own (`holdOwnSpace`). Not saved: a relaunch shares again.
    @ObservationIgnored public private(set) var gatherSources: Set<String> = []
    @ObservationIgnored private var gathering = false

    /// True while the app leaves (a quit under way, a relaunch committed): the window order the next launch restores
    /// stays the person's. The leave's own moves (each window ordered out for a relaunch, an incognito window closed, a
    /// sheet ended) hand the key to the window behind, which must never become the saved front (Lawrence, 2026-12-05:
    /// Restart cmux UI "goes to wrong window after restart"). Derived, never set and cleared: a refused quit or an
    /// abandoned install ends it with nothing to forget.
    @ObservationIgnored private var holdsOrder: () -> Bool = { false }
    /// The window server's order of the app's windows, front first: the first move after a hold starts from it, so a
    /// move the hold dropped (a refused quit's) is not lost.
    @ObservationIgnored private var screenOrder: () -> [String] = { [] }
    @ObservationIgnored private var droppedMoves = false

    public init() {}

    /// The App's answers for ``ordered(_:inFront:)``: whether the app is leaving, and the window server's order.
    public func holdOrder(while leaving: @escaping () -> Bool, screenOrder: @escaping () -> [String]) {
        holdsOrder = leaving
        self.screenOrder = screenOrder
    }

    /// Window `id` came to the front (a key change, an order in front) or went behind the others: the recency, saved as
    /// the restore order, follows it, except while the app leaves. True when the order changed: the caller saves it then,
    /// so the order on disk never waits for the quit's last write (a quit step past its limit skips that write).
    @discardableResult
    public func ordered(_ id: String, inFront: Bool) -> Bool {
        if holdsOrder() { droppedMoves = true; return false }
        let shown = droppedMoves ? screenOrder() : [], before = value.recency
        droppedMoves = false
        apply { if !shown.isEmpty { $0.restack(shown) }; if inFront { $0.activate(id) } else { $0.moveToBack(id) }; return WindowRegistry.Changes() }
        return value.recency != before
    }

    /// Runs `body`, a Move Space into window `id` that takes workspaces from `givers`: the givers stop viewing shared
    /// spaces, `id` views them again, and a space the gather's own repairs give a window does not end its entry.
    @discardableResult
    public func gather<T>(into id: String, from givers: [String], _ body: () throws -> T) rethrows -> T {
        gatherSources.remove(id)
        gatherSources.formUnion(givers)
        gathering = true
        defer {
            gathering = false
            gatherSources = gatherSources.filter { value.window($0) != nil }
        }
        return try body()
    }

    /// Window `id` entered a space (`WindowState.onProfileChange`): outside a gather it views shared spaces again.
    public func spaceEntered(_ id: String) { if !gathering { gatherSources.remove(id) } }

    /// Window `id`, opened for moved content on the space that content left, lists only its own workspaces until it
    /// enters a space (its own, once they are pinned there): it is no view of the space it is leaving (#45984).
    public func holdOwnSpace(_ id: String) { gatherSources.insert(id) }

    /// Whether window `id` is one the launch brings back (the launch window, or one of the `saved` windows the
    /// restore opens) while the launch runs. Only such a window stands in for its rows (saved rows, the connecting
    /// machines' loading bars) and shows in place. A window this run opens, also while the launch runs or after a
    /// restore that gave up (`isLaunching` stays set then), is new: it lists its own live rows from its first frame
    /// and opens like a new window (https://github.com/manaflow-ai/cmux/issues/38128).
    public func restoresSession(_ id: String, launchWindow: String?, saved: [String]?) -> Bool {
        isLaunching && (id == launchWindow || saved?.contains(id) == true)
    }

    /// Runs one transition; returns what it changed.
    @discardableResult
    public func apply(_ transition: (inout WindowRegistry) -> WindowRegistry.Changes) -> WindowRegistry.Changes {
        var next = value
        let changes = transition(&next)
        if next != value {
            let before = value
            value = next
            // The answers follow from the lists, the incognito windows and the discarded workspaces alone: a window
            // that comes to the front, moves or closes with its list kept changes none.
            if !Self.sameAnswers(before, next) { refreshWorkspaceAnswers() }
        }
        return changes
    }

    /// Whether `old` and `new` give every workspace the same window kind and owner. Lists that no transition wrote
    /// share storage (the compare is O(windows) then); a reconcile writes each list again, and the compare reads them.
    private static func sameAnswers(_ old: WindowRegistry, _ new: WindowRegistry) -> Bool {
        old.incognito == new.incognito && old.discarding == new.discarding && old.windows.count == new.windows.count
            && zip(old.windows, new.windows).allSatisfy { $0.id == $1.id && $0.workspaceIDs == $1.workspaceIDs && $0.guests == $1.guests }
    }

    /// Drops every launch-snapshot membership (the restore): each window's readers hear only their own window's entry.
    public func clearProvisional() {
        for id in provisional.keys { provisional[id] = nil }
    }

    /// Workspaces window `id` lists, in order.
    public func members(of id: String) -> [String] { value.window(id)?.workspaceIDs ?? provisional[id] ?? [] }

    /// What closes read of this registry since the last `takeCloseWork()` (`WorkspaceCloseWork`).
    @ObservationIgnored public private(set) var closeWork = WorkspaceCloseWork()

    /// The counts since the last call; counts from zero again.
    public func takeCloseWork() -> WorkspaceCloseWork {
        defer { closeWork = WorkspaceCloseWork() }
        return closeWork
    }

    /// What membership turns did since the last `takeMembershipWork()` (`WindowMembershipWork`).
    @ObservationIgnored public private(set) var membershipWork = WindowMembershipWork()

    /// The counts since the last call; counts from zero again.
    public func takeMembershipWork() -> WindowMembershipWork {
        defer { membershipWork = WindowMembershipWork() }
        return membershipWork
    }

    /// Runs one build of a daemon's workspace order for a membership turn, counted in `membershipWork`.
    public func orderBuild<Order>(_ build: () -> Order) -> Order {
        membershipWork.orderBuilds += 1
        return build()
    }

    /// The windows a selection repair visits, counted in `closeWork`: every window, or window `only` alone. A close
    /// names its window: the rows it hides are that window's, and no other window lists them (one window owns a
    /// workspace, `WindowRegistry.violations`), so no other selection can change and no other list is read.
    public func repairs(only: String? = nil) -> [WindowRegistry.Window] {
        let windows = only.map { id in value.windows.filter { $0.id == id } } ?? value.windows
        closeWork.repairedWindows += windows.count
        closeWork.repairedIDs += windows.reduce(0) { $0 + $1.workspaceIDs.count }
        return windows
    }

    /// The rows a window shows for a selection repair: `visible` (the members its room shows), then `keeping` when it is
    /// one of `members` that the room leaves out. Only `keeping` can come twice, so it alone is looked for, once in each
    /// list (counted in `closeWork`). Every member was compared with every one before it here, on each repair:
    /// 1,999,000 compares for a window of 2,000 workspaces, at each close's press and in each membership reconcile.
    public func rows(_ visible: [String], of members: [String], keeping: String?) -> [String] {
        guard let keeping else { return visible }
        closeWork.memberCompares += members.count + visible.count
        return members.contains(keeping) && !visible.contains(keeping) ? visible + [keeping] : visible
    }

    /// The ones of `ids` (a window's parked workspaces) that window `id` does not list, for its `showWorkspace` (one
    /// run, counted in `closeWork`): one lookup of the owner index for each, never a set of the window's whole list
    /// (826 ids per workspace switch and per close in a large session). Its own list is searched only for an id
    /// another window lists first (a broken invariant, `WindowRegistry.violations`); a window not registered yet
    /// answers from its launch snapshot (`provisional`), as `members(of:)` does.
    public func unlisted(_ ids: some Sequence<String>, in id: String) -> Set<String> { // perf-hot: 0.01ms workspace-switch (O(parked))
        let registry = value
        let window = registry.window(id)
        let launch = window == nil ? Set(provisional[id] ?? []) : []
        var unlisted: Set<String> = []
        closeWork.showCalls += 1
        for workspace in ids {
            closeWork.shownIDs += 1
            let owner = registry.owner(of: workspace)
            if owner == id || window?.guests.contains(workspace) == true { continue }
            var listed = launch.contains(workspace)
            if let window, owner != nil {
                closeWork.shownIDs += window.workspaceIDs.count
                listed = window.workspaceIDs.contains(workspace)
            }
            if !listed { unlisted.insert(workspace) }
        }
        return unlisted
    }

    /// The window that lists `workspaceID` (`value.owner(of:)`); observes that workspace's entry only.
    public func owner(ofWorkspace workspaceID: String) -> String? { ownerByWorkspace[workspaceID] }

    /// Writes the window kind and owner of each workspace whose answer changed, and of no other: one new workspace
    /// writes its own two entries, in a large session as in one of 60 (`membershipWork.answerWrites`).
    /// A write of an equal value notified nobody before too, but it read its slot through the observation registrar
    /// (a key path made for each read): two per workspace, 2.5 ms of main thread per new workspace in a large session
    /// (NEW WORKSPACE 800). The walk that is left compares plain values: one dictionary read per listed workspace.
    private func refreshWorkspaceAnswers() {
        var next: [String: (incognito: Bool, owner: String?)] = [:]
        next.reserveCapacity(answered.count + 1)
        // The first window that lists a workspace owns it (`WindowRegistry.owner(of:)`).
        for window in value.windows {
            let incognito = value.isIncognito(window.id)
            for id in window.workspaceIDs where next[id] == nil && !window.guests.contains(id) { next[id] = (incognito: incognito, owner: window.id) }
        }
        for id in value.discarding { next[id] = (incognito: true, owner: next[id]?.owner) }
        for (id, old) in answered where next[id] == nil {
            incognitoByWorkspace[id] = nil
            membershipWork.answerWrites += 1
            if old.owner != nil { ownerByWorkspace[id] = nil; membershipWork.answerWrites += 1 }
        }
        for (id, answer) in next {
            let old = answered[id]
            if old?.incognito != answer.incognito { incognitoByWorkspace[id] = answer.incognito; membershipWork.answerWrites += 1 }
            if old?.owner != answer.owner { ownerByWorkspace[id] = answer.owner; membershipWork.answerWrites += 1 }
        }
        answered = next
    }
}
