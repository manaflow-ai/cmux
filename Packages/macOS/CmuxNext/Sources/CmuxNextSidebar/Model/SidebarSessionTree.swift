import CmuxNextDesign
public import Foundation
public import Observation

/// What the session tree draws: which workspace's agent started each workspace's agent (as acpmux
/// keeps `spawnedBy`), and each workspace's pull requests.
public nonisolated struct SidebarSessionTreeState: Hashable, Sendable {
    /// A child workspace to the workspace whose session started it.
    public var parents: [WorkspaceID: WorkspaceID]
    public var pullRequests: [WorkspaceID: SidebarPullRequestBadge]
    /// What each workspace's agents are doing, as acpmux decided it (the lanes); a workspace
    /// without a lane is read from its own row (`SidebarAgentState.of`).
    public var states: [WorkspaceID: SidebarAgentState] {
        get { stateStorage }
        set {
            stateStorage = newValue
            laneStates = newValue
            needsPerson = Set(newValue.compactMap { Self.needsPerson($0.value) ? $0.key : nil })
        }
    }
    /// ``states``' storage: ``setState(_:for:)`` writes one workspace in it without the pass over every state that
    /// a write of the whole map makes.
    private var stateStorage: [WorkspaceID: SidebarAgentState]

    /// Sets one workspace's agent state (nil: it has none), keeping ``needsPerson`` by that workspace alone. For the
    /// live tree, where `laneStates` are the states.
    public mutating func setState(_ state: SidebarAgentState?, for id: WorkspaceID) {
        stateStorage[id] = state
        laneStates[id] = state
        if let state, Self.needsPerson(state) { needsPerson.insert(id) } else { needsPerson.remove(id) }
    }
    /// The complete lane state map used for hidden-row visibility. `shape` keeps only the blocked projection in
    /// `states` so ordinary lane ticks do not invalidate the layout options, while this map preserves lane precedence
    /// over a stale hook state on the workspace row. It is intentionally excluded from value identity below.
    var laneStates: [WorkspaceID: SidebarAgentState]
    /// Agent-started sessions whose current state needs the person. This small projection lets the live tree
    /// distinguish a visibility-changing blocked transition from ordinary state ticks without comparing every lane.
    public private(set) var needsPerson: Set<WorkspaceID>
    /// Parents whose subtree the user folded: their descendants draw as the parent's roll-up.
    public var collapsed: Set<WorkspaceID>
    /// Parents below the top level the user opened (`foldsDeep` folds the others).
    public var opened: Set<WorkspaceID>
    /// Lineage nesting's default (Leo 2026-10-21, "didn't need to show up on the side by default"):
    /// a parent drawn below the top level starts folded, so a coordinator shows its lanes and each
    /// lane's own sessions wait in its roll-up until opened.
    public var foldsDeep: Bool
    /// Sessions started by agents stay out of the list (`sidebar.showAgentSessions` off, the default; Leo 2026-11-25
    /// about the nested helper sessions: "idk who asked for those in teh sidebar. it's weird"): a workspace with a
    /// parent draws no row, except one that needs the person (``SidebarAgentState/blocked``), one whose turn runs
    /// (``SidebarAgentState/running``; Leo 2026-12-06, of "16 sessions are working": "just show these on my sidebar
    /// and give them proper names") and one in `keeps` (the
    /// selection: a session opened from Command-K, a notification or its parent chat's list shows while selected).
    /// Those draw as their own top-level rows, never nested under a parent (Leo 2026-11-27, of the sidebar: "the
    /// subagent sessoins being hidden per workspace"): no ancestor comes back with them. The parent chat lists them
    /// (Session Info's Subagents).
    public var hidesStarted: Bool
    /// The agent-started sessions that draw while `hidesStarted` hides the rest: the selected ones.
    public var keeps: Set<WorkspaceID>

    public init(parents: [WorkspaceID: WorkspaceID] = [:], pullRequests: [WorkspaceID: SidebarPullRequestBadge] = [:],
                states: [WorkspaceID: SidebarAgentState] = [:], collapsed: Set<WorkspaceID> = [],
                opened: Set<WorkspaceID> = [], foldsDeep: Bool = false, hidesStarted: Bool = false,
                keeps: Set<WorkspaceID> = []) {
        self.init(parents: parents, pullRequests: pullRequests, states: states, laneStates: states,
                  collapsed: collapsed, opened: opened, foldsDeep: foldsDeep, hidesStarted: hidesStarted, keeps: keeps)
    }

    private init(parents: [WorkspaceID: WorkspaceID], pullRequests: [WorkspaceID: SidebarPullRequestBadge],
                 states: [WorkspaceID: SidebarAgentState], laneStates: [WorkspaceID: SidebarAgentState],
                 collapsed: Set<WorkspaceID>, opened: Set<WorkspaceID>, foldsDeep: Bool, hidesStarted: Bool,
                 keeps: Set<WorkspaceID>) {
        self.parents = parents
        self.pullRequests = pullRequests
        self.stateStorage = states
        self.laneStates = laneStates
        self.needsPerson = Set(states.compactMap { Self.needsPerson($0.value) ? $0.key : nil })
        self.collapsed = collapsed
        self.opened = opened
        self.foldsDeep = foldsDeep
        self.hidesStarted = hidesStarted
        self.keeps = keeps
    }

    /// `laneStates` is a visibility source carried through `shape`, not part of the layout shape's identity. The
    /// synthesized identity would make every running/idle tick invalidate the sidebar's order cache.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.parents == rhs.parents && lhs.pullRequests == rhs.pullRequests && lhs.states == rhs.states
            && lhs.needsPerson == rhs.needsPerson && lhs.collapsed == rhs.collapsed && lhs.opened == rhs.opened
            && lhs.foldsDeep == rhs.foldsDeep && lhs.hidesStarted == rhs.hidesStarted && lhs.keeps == rhs.keeps
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(parents)
        hasher.combine(pullRequests)
        hasher.combine(states)
        hasher.combine(needsPerson)
        hasher.combine(collapsed)
        hasher.combine(opened)
        hasher.combine(foldsDeep)
        hasher.combine(hidesStarted)
        hasher.combine(keeps)
    }

    /// Whether `state` keeps an agent-started session drawn while `hidesStarted` hides the rest: a question or a
    /// permission waits on the person (nothing waiting on them is ever hidden), or a turn runs. Leo 2026-12-06, of
    /// his coordinator's "16 sessions are working": "just show these on my sidebar and give them proper names". A
    /// working agent session draws while it works and hides again once its turn ends.
    public static func needsPerson(_ state: SidebarAgentState) -> Bool { state == .blocked || state == .running }

    /// The agent-started sessions `hidesStarted` leaves out of the list, as indices into `ids` (one list's workspaces,
    /// nil: a group or an item); none while it is off. `state` reads a row's state by index. A kept row (it needs the
    /// person, or `keeps` holds it) stays alone: its agent-started ancestors stay hidden, since it draws flat.
    public func hiddenStarted(_ ids: [WorkspaceID?], state: (Int) -> SidebarAgentState) -> Set<Int> {
        guard hidesStarted, !parents.isEmpty else { return [] }
        var kept: Set<WorkspaceID> = []
        for (index, id) in ids.enumerated() {
            guard let id, parents[id] != nil, keeps.contains(id) || Self.needsPerson(state(index)) else { continue }
            kept.insert(id)
        }
        var hidden: Set<Int> = []
        for (index, id) in ids.enumerated() {
            if let id, parents[id] != nil, !kept.contains(id) { hidden.insert(index) }
        }
        return hidden
    }

    /// Whether a patch from `old` to `new` shows or hides an agent-started row while `hidesStarted` is on: it began or
    /// stopped waiting on the person. Its step, title or preview changes nothing of the sort.
    public func patchChangesHidden(from old: SidebarWorkspace?, to new: SidebarWorkspace) -> Bool {
        guard hidesStarted, parents[new.id] != nil, !keeps.contains(new.id) else { return false }
        let lane = states[new.id]
        guard let old else { return Self.needsPerson(SidebarAgentState.of(new, lane: lane)) }
        return Self.needsPerson(SidebarAgentState.of(old, lane: lane)) != Self.needsPerson(SidebarAgentState.of(new, lane: lane))
    }

    /// Whether the parent `id`, drawn at `depth`, folds its subtree: the user folded it, or it is
    /// below the top level (`foldsDeep`) and the user did not open it.
    public func isFolded(_ id: WorkspaceID, depth: Int) -> Bool {
        collapsed.contains(id) || (foldsDeep && depth > 0 && !opened.contains(id))
    }

    /// The ancestors `id` draws under in one list, nearest first, as `SidebarLayout.treeChildren` nests it: the
    /// chain of parents `inList` holds; a parent outside the list ends it (that row is a root there). A chain that
    /// runs into a cycle draws no nesting at all: empty.
    public func drawnAncestors(of id: WorkspaceID, inList: (WorkspaceID) -> Bool) -> [WorkspaceID] {
        var seen: Set<WorkspaceID> = [id]
        var ancestors: [WorkspaceID] = []
        var current = id
        while let parent = parents[current], inList(parent) {
            guard seen.insert(parent).inserted else { return [] } // a cycle: every row of it is a root
            ancestors.append(parent)
            current = parent
        }
        return ancestors
    }

    /// Whether a folded ancestor hides `id` (its roll-up counts it) in one of `lists`, each a membership test of
    /// one list that lists `id` (the sidebar model's `listsHolding`: a workspace may be listed twice).
    public func hidesInFold(_ id: WorkspaceID, lists: [(WorkspaceID) -> Bool]) -> Bool {
        guard !hidesStarted else { return false } // no folds while agent-started rows hide (`treeRows`)
        guard !collapsed.isEmpty || foldsDeep else { return false }
        return lists.contains { list in
            let ancestors = drawnAncestors(of: id, inList: list)
            // The last ancestor is the root (depth 0); each one before it is one deeper.
            return ancestors.enumerated().contains { isFolded($0.element, depth: ancestors.count - 1 - $0.offset) }
        }
    }

    /// Whether a patch from `old` to `new` changes a folded ancestor's roll-up: `new` hides in a fold
    /// and its counted state moved. A hidden session's step, title or preview (many a second while
    /// it works) changes nothing drawn, so it lays nothing out (ask-268456b5a0). `lists` as ``hidesInFold(_:lists:)``
    /// takes them; by default one list holding every row.
    public func patchChangesRollUp(from old: SidebarWorkspace?, to new: SidebarWorkspace,
                                   lists: [(WorkspaceID) -> Bool] = [{ _ in true }]) -> Bool {
        guard hidesInFold(new.id, lists: lists) else { return false }
        guard let old else { return true }
        let lane = states[new.id]
        return SidebarAgentState.of(old, lane: lane) != SidebarAgentState.of(new, lane: lane)
    }

    /// What the order and the Command-numbers need: the parents and the folds.
    /// While `hidesStarted` hides, it keeps the agent-started rows acpmux says wait on the person (their states, as
    /// `hiddenStarted` reads them), so the order shows what the list draws; no other state, which changes many times
    /// a second.
    public var shape: SidebarSessionTreeState {
        let waiting = hidesStarted ? states.filter { Self.needsPerson($0.value) && parents[$0.key] != nil } : [:]
        return SidebarSessionTreeState(parents: parents, pullRequests: [:], states: waiting, laneStates: states,
                                       collapsed: collapsed, opened: opened, foldsDeep: foldsDeep,
                                       hidesStarted: hidesStarted, keeps: keeps)
    }

    /// The state fields that can move a tree row, excluding lane states and pull-request answers. The live tree uses
    /// ``needsPerson`` separately so a blocked transition remains a shape change while ordinary work stays on the
    /// cheap state revision.
    fileprivate var structuralIdentity: SidebarSessionTreeState {
        var copy = self
        copy.states = [:]
        copy.pullRequests = [:]
        return copy
    }
}

/// The session tree's live state; nil while `sidebar.sessionTree` is off and no session has a parent, so the list
/// draws as before. The app's feed (`SidebarSessionTreeFeed`) writes it; the list and Command-number order read it.
@Observable @MainActor
public final class SidebarSessionTree {
    public static let shared = SidebarSessionTree()

    public var state: SidebarSessionTreeState? {
        get {
            access(keyPath: \.state)
            return liveState
        }
        set {
            let oldValue = liveState
            withMutation(keyPath: \.state) { liveState = newValue }
            let state = newValue
            // Only the agents' states moved (a lane's turn started or ended, many a second across 10,000 sessions):
            // `statesRevision`, which redraws no row unless a folded parent rolls them up. Anything else: the shape.
            if state?.parents != oldValue?.parents { parentsRevision &+= 1 }
            // Only agent-started rows draw by their state (a working or blocked one shows while the rest hide), so a
            // top-level lane's turn starting or ending stays on the cheap state path.
            let nowNeedsPerson = state.map { s in s.needsPerson.filter { s.parents[$0] != nil } }
            let wasNeedsPerson = oldValue.map { s in s.needsPerson.filter { s.parents[$0] != nil } }
            // Pull-request answers travel in the same feed value as lane states, but badges patch their rows through
            // `pullRequestsRevision`. Compare only the tree's structural identity here so a badge read does not lay
            // out the whole sidebar. A state write with the same structural identity takes the cheap state path.
            if state?.structuralIdentity != oldValue?.structuralIdentity || nowNeedsPerson != wasNeedsPerson {
                shapeRevision &+= 1
            } else {
                statesRevision &+= 1
            }
        }
    }
    /// ``state``'s storage, so ``setAgentState(_:for:)`` writes one workspace's state in place.
    @ObservationIgnored private var liveState: SidebarSessionTreeState?

    /// Sets one workspace's agent state in the live tree (nil: it has none): what a write of ``state`` with that one
    /// state changed does, without comparing or copying the tree. It moves `shapeRevision` when the workspace starts
    /// or stops needing the person, else `statesRevision`; nothing while the tree is off or the state is the same.
    public func setAgentState(_ agent: SidebarAgentState?, for id: WorkspaceID) {
        guard liveState != nil, liveState?.states[id] != agent else { return }
        let needed = liveState?.needsPerson.contains(id) == true
        withMutation(keyPath: \.state) { liveState?.setState(agent, for: id) }
        // Only an agent-started row shows or hides when it starts or stops needing the person or working; a person's
        // own chat starting or ending a turn (many a second) stays on the cheap state revision.
        let started = liveState?.parents[id] != nil
        if started, needed != (agent.map { SidebarSessionTreeState.needsPerson($0) } ?? false) { shapeRevision &+= 1 } else { statesRevision &+= 1 }
    }
    /// The lineage drawn last while acpmux's lanes were live (child to parent), kept across launches: the last run's,
    /// then this run's. While the lanes are not live (a launch before the watch's first page, a watch gap) the feed
    /// keeps these parents, so the rows nest from the first frame as they were and nothing un-nests and nests again
    /// when the lanes land (Leo, 2026-11-22, after a relaunch: "the sidebar re-rendered/re-ordered with some
    /// animations").
    @ObservationIgnored public var savedParents: [WorkspaceID: WorkspaceID] = [:] {
        didSet {
            guard savedParents != oldValue else { return }
            defaults.set(Dictionary(uniqueKeysWithValues: savedParents.map { ($0.key.rawValue, $0.value.rawValue) }),
                         forKey: Self.lineageKey)
        }
    }
    @ObservationIgnored public var fixtureParents: [WorkspaceID: WorkspaceID] = [:] // captures only (`pinningFixture`)
    public var pullRequests: [WorkspaceID: SidebarPullRequestBadge] = [:] { didSet { pullRequestsRevision &+= 1 } } // with the tree on or off
    /// The parents the user folded (a chevron on the row), kept across launches.
    public private(set) var collapsed: Set<WorkspaceID> { didSet { shapeRevision &+= 1 } }
    /// The parents below the top level the user opened (they start folded), kept across launches.
    public private(set) var opened: Set<WorkspaceID> { didSet { shapeRevision &+= 1 } }
    /// Whether sessions started by agents list in the sidebar (nested under their parents, as before); nil reads the
    /// person's setting `sidebar.showAgentSessions` (off by default: they hide, `SidebarSessionTreeState.hidesStarted`).
    /// A test pins it.
    public var showsStartedOverride: Bool?
    /// `sidebar.showAgentSessions`, or the override.
    public var showsStarted: Bool { showsStartedOverride ?? DesignSettings.shared.sidebarSections.showAgentSessions }
    /// Moves on every write of the tree other than its agents' states alone (on or off, parents, pull requests in the
    /// tree, folds): what the list draws changes. A render compares this counter, never the tree's whole-list
    /// dictionaries (cmuxterm-hq#13493).
    public private(set) var shapeRevision: UInt64 = 0
    /// Moves on every write that changed the lineage (`SidebarSessionTreeState.parents`, nil and empty apart): a
    /// restore's arrival (`SidebarView.isRestoreArrival`) compares this, never the parents dictionary.
    public private(set) var parentsRevision: UInt64 = 0
    /// Moves on a write that changed only the agents' states (`SidebarSessionTreeState.states`).
    public private(set) var statesRevision: UInt64 = 0
    /// Moves on every write of `pullRequests`.
    public private(set) var pullRequestsRevision: UInt64 = 0
    @ObservationIgnored private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard, showsStarted: Bool? = nil) {
        self.defaults = defaults
        showsStartedOverride = showsStarted
        collapsed = Set((defaults.stringArray(forKey: Self.collapsedKey) ?? []).map(WorkspaceID.init))
        opened = Set((defaults.stringArray(forKey: Self.openedKey) ?? []).map(WorkspaceID.init))
        savedParents = Dictionary(((defaults.dictionary(forKey: Self.lineageKey) as? [String: String]) ?? [:])
            .map { (WorkspaceID($0.key), WorkspaceID($0.value)) }) { first, _ in first }
        // The first frame nests its rows as the last run drew them.
        if !savedParents.isEmpty { liveState = SidebarSessionTreeState(parents: savedParents) }
    }

    /// Forgets the saved lineage, and the tree it seeded if no feed pass replaced it (no acpmux here: no lanes will).
    public func dropSavedLineage() {
        if let seeded = state, seeded == SidebarSessionTreeState(parents: savedParents) { state = nil }
        savedParents = [:]
    }

    /// What the list draws: the live state with the user's folds, a parent below the top level
    /// folded until opened; nil while the tree is off.
    public var drawn: SidebarSessionTreeState? { drawn(keeping: []) }

    /// ``drawn`` with `selection` drawn too: while agent-started sessions hide (``showsStarted`` off), a selected one
    /// (Command-K, a notification, the needs-you tray, its parent chat's list) shows as its own row, and stays after
    /// the selection moves on (`SidebarModel.keptStartedRows`). Only sessions with a parent change the answer.
    public func drawn(keeping selection: Set<WorkspaceID>) -> SidebarSessionTreeState? {
        let hides = !showsStarted
        return state.map { live in
            var drawn = live
            (drawn.collapsed, drawn.opened, drawn.foldsDeep) = (collapsed, opened, true)
            drawn.hidesStarted = hides
            if hides, !selection.isEmpty { drawn.keeps = selection.filter { live.parents[$0] != nil } }
            return drawn
        }
    }

    /// Folds or opens the subtree under `id`. `folded`: whether its row draws it folded now (a
    /// parent below the top level starts folded); nil reads the user's own fold.
    public func toggle(_ id: WorkspaceID, folded: Bool? = nil) {
        fold(.init(op: "toggle", id: id.rawValue, folded: folded))
    }

    /// Opens every fold above `id` (a selected session, or one the needs-you tray goes to) in each of `lists`
    /// (`hidesInFold`): only the parents it draws under there, so a parent in another list, or a cycle, opens nothing.
    public func reveal(_ id: WorkspaceID, lists: [(WorkspaceID) -> Bool]) {
        guard let parents = state?.parents else { return }
        fold(.init(op: "reveal", id: id.rawValue, lists: lists.map { parents.values.filter($0).map(\.rawValue) }))
    }

    /// Asks Rust's `sidebar_session_tree` (`Folds::toggled`, `revealed`) for the folds after `request` and saves them. A
    /// toggle drops each fold that is no longer a parent in the live tree (a closed workspace, or one whose sub-sessions
    /// ended) once the tree has parents, so the saved list never outgrows it; `reveal` (which runs for the restored
    /// selection at launch, while the lanes may still be loading) never prunes, and answers nil when nothing changes.
    private func fold(_ request: RustSessionTree.Folds) {
        var request = request
        (request.collapsed, request.opened) = (collapsed.map(\.rawValue), opened.map(\.rawValue))
        request.parents = state.map { Dictionary(uniqueKeysWithValues: $0.parents.map { ($0.key.rawValue, $0.value.rawValue) }) }
        guard let folds = RustSessionTree.folds(request) else { return }
        (collapsed, opened) = (Set(folds.collapsed.map(WorkspaceID.init)), Set(folds.opened.map(WorkspaceID.init)))
        defaults.set(folds.collapsed.sorted(), forKey: Self.collapsedKey)
        defaults.set(folds.opened.sorted(), forKey: Self.openedKey)
    }

    static let collapsedKey = "sidebar.sessionTree.collapsed"
    static let openedKey = "sidebar.sessionTree.opened"
    static let lineageKey = "sidebar.sessionTree.savedLineage"
}
