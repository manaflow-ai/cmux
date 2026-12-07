import CmuxNextCompat
public import CmuxNextDaemon
public import CmuxNextSettings
public import Foundation

/// The workspaces, panes and tabs a pasted cmux link can name (`cmux-nightly://workspace/ws_…`, Copy
/// Link to Workspace), by their resource ids, for every agent page's link chips (webviews
/// `chips/cmuxLinkPlaces.ts`, the `linkPlaces` push). Plumbing only: ``follow(_:titles:)`` serializes the
/// workspace list the App already mirrors from every machine's daemon (`machines.allWorkspaces`, the
/// list `DeepLinkNavigator` opens such a link from); the page parses and draws. The page's only daemon
/// path is its host, and only the App holds every machine's tree.
///
/// App-wide like Needs you's marks, so ``AgentPaneAttentionTabs`` holds the one list
/// (``AgentPaneAttentionTabs/places``). Each page gets the whole list at load and handshake; after
/// that a rename sends only the renamed places (`linkPlacesChanged`, ``AgentPaneLinkPlacesOwed``) and
/// any other change the whole latest list (the page keeps one map per whole push), held per pane to one
/// per turn and while nobody sees it (``AgentPaneShownPushes``). Ids and titles only, so a chip never
/// asks per link.
///
/// Each workspace has its own observation (``ObservedItems``; PATTERNS.md targeted observation): a
/// title change in one workspace (an agent's title spinner) names that workspace's places only, and the
/// list is joined when a page reads it. One observation over every workspace named every tab of the
/// session again on each change, under tracking: ~85% of the NIGHTLY 85b099928a8a main thread.
@MainActor
public final class AgentPaneLinkPlaces {
    /// The App's list is ``AgentPaneAttentionTabs/places``; a test may use its own.
    public init() {}

    /// The places, in the order the App walked them (local machine first), at most ``maximumPlaces``:
    /// the workspaces' lists, joined on the first read after a change.
    public var places: [Place] {
        if lazyDirty { refreshLazy() }
        if let joined { return joined }
        let list = Array(slices.joined().prefix(Self.maximumPlaces))
        joined = list
        return list
    }
    /// Each listed workspace's places, in list order.
    private var slices: [[Place]] = []
    /// ``places`` as joined last; nil after a change.
    private var joined: [Place]? = []
    /// The pages pushed so far, held weakly, for the pushes on a change.
    private let views = NSHashTable<AgentPaneView>.weakObjects()
    /// What each page pushed so far is owed since its last push, by page.
    private var owed: [ObjectIdentifier: AgentPaneLinkPlacesOwed] = [:]
    /// ``places`` by id, the last of an id listed twice as the page keeps it, for the renamed places a
    /// page is owed; nil after a change that adds, drops or moves places (made again from ``places`` at
    /// the next rename sent).
    private var byID: [String: Place]?
    /// The ids ``places`` lists more than once (two machines' workspaces): a rename of one is sent as
    /// the page keeps it, the last, so ``byID`` is made again.
    private var listedTwice: Set<String> = []
    /// The App's watch of the workspace list (``follow(_:titles:)``).
    private var watch: Task<Void, Never>?
    /// One observation per workspace, by object and machine name (two machines' workspaces may share an id).
    private var observed: ObservedItems<WorkspaceModel, [Place]>?
    /// Incremented on each ``follow(_:titles:)`` so a cancelled watch or item task cannot patch a newer follow.
    private var followGeneration: UInt64 = 0
    /// The workspaces listed last, in order, and the machine name of each (nil for this Mac).
    private var listed: [WorkspaceModel] = []
    private var hosts: [ObjectIdentifier: String] = [:]
    private var titles = Titles.records
    /// Lazy bus-driven mode (`followLazy`): zero eager per-workspace Tasks; refreshes on demand or bus delta.
    private var lazyStores: (@MainActor () -> [(store: DaemonStore, host: String?)]?)?
    private var busTokens: [ObjectIdentifier: DaemonBusToken] = [:]
    private var lazyDirty = false
    private var lazySliceIndex: [String: Int] = [:]

    /// Most places one push carries (the page keeps as many, `MAX_PLACES`).
    public static let maximumPlaces = 4_096

    /// One workspace, pane or tab as a chip names it.
    public nonisolated struct Place: Hashable, Sendable {
        public enum Kind: String, Sendable { case workspace, pane, tab }
        /// `ws_…`, `pane_…` or `tab_…`.
        public var id: String
        public var kind: Kind
        public var title: String
        /// The machine it is on, nil for this Mac.
        public var host: String?
        /// A pane's or tab's workspace, by its title.
        public var workspace: String?

        public init(id: String, kind: Kind, title: String, host: String? = nil, workspace: String? = nil) {
            self.id = id
            self.kind = kind
            self.title = title
            self.host = host
            self.workspace = workspace
        }

        var json: CmuxNextSettings.JSONValue {
            var object: [String: CmuxNextSettings.JSONValue] = ["id": .string(id), "kind": .string(kind.rawValue), "title": .string(title)]
            if let host { object["host"] = .string(host) }
            if let workspace { object["workspace"] = .string(workspace) }
            return .object(object)
        }
    }

    /// The names the person sees (review of #38166, F4): a workspace as its sidebar row and title bar
    /// name it (an unnamed one by its front tab), a tab as its strip names it (an agent chat by its
    /// chat's title, a page by its page's, never the `about:blank` its record carries). The App passes
    /// the sidebar's sources (`shownWorkspaceName`, `SidebarBridge.tabTitle`); ``records`` reads the
    /// records alone.
    public struct Titles {
        public var workspace: @MainActor (WorkspaceModel) -> String
        /// A tab's name in its workspace, made once per workspace's places (the sidebar's rule reads live stores).
        public var tabs: @MainActor () -> (WorkspaceModel, TabModel) -> String

        public init(workspace: @escaping @MainActor (WorkspaceModel) -> String,
                    tabs: @escaping @MainActor () -> (WorkspaceModel, TabModel) -> String) {
            self.workspace = workspace
            self.tabs = tabs
        }

        /// The records' own names (tests): an unnamed workspace by its front tab's record.
        public static var records: Titles {
            Titles(workspace: { workspace in
                let front = workspace.screens.flatMap(\.panes).first.flatMap { AgentPaneLinkPlaces.frontTab(of: $0) }?.displayTitle
                return workspace.isUnnamed ? (front.flatMap { $0.isEmpty ? nil : $0 } ?? workspace.displayName) : workspace.displayName
            }, tabs: { { _, tab in tab.displayTitle } })
        }
    }

    /// Zero-eager-Task follow driven by ``DaemonEntityBus`` deltas: does zero work while no agent page
    /// is attached, and patches only changed workspaces on bus deltas when pages are open.
    public func followLazy(stores: @escaping @MainActor () -> [(store: DaemonStore, host: String?)]?, titles: Titles) {
        watch?.cancel(); watch = nil
        observed?.cancelAll(); observed = nil
        busTokens.removeAll()
        self.titles = titles
        self.lazyStores = stores
        followGeneration &+= 1
        let generation = followGeneration
        lazyDirty = true
        watch = Task { [weak self] in
            for await trigger in ObservationStream({ ObservationTrigger(stores()) }) {
                guard let self, self.followGeneration == generation, let current = trigger.value else {
                    self?.busTokens.removeAll()
                    return
                }
                self.rebindLazyBuses(current, generation: generation)
            }
        }
    }

    private func rebindLazyBuses(_ current: [(store: DaemonStore, host: String?)], generation: UInt64) {
        let keep = Set(current.map { ObjectIdentifier($0.store) })
        for key in Array(busTokens.keys) where !keep.contains(key) { busTokens[key] = nil }
        for entry in current where busTokens[ObjectIdentifier(entry.store)] == nil {
            busTokens[ObjectIdentifier(entry.store)] = entry.store.bus.onDeltas { [weak self] batch in
                self?.handleLazyDelta(batch, store: entry.store, host: entry.host, generation: generation)
            }
        }
        lazyDirty = true
        if !views.allObjects.isEmpty { refreshLazy() }
    }

    private func handleLazyDelta(_ batch: DaemonDeltaBatch, store: DaemonStore, host: String?, generation: UInt64) {
        guard generation == followGeneration else { return }
        guard !views.allObjects.isEmpty else { lazyDirty = true; return }
        guard !lazyDirty, !batch.touchesWorkspaceList else { lazyDirty = true; refreshLazy(); return }
        var renamed: [Place] = [], structural = false
        for wsID in batch.workspacesChanged {
            guard let pos = lazySliceIndex[wsID], slices.indices.contains(pos), listed.indices.contains(pos) else { structural = true; break }
            let next = Self.places(of: listed[pos], host: host, titles: titles), old = slices[pos]
            guard next != old else { continue }
            slices[pos] = next
            if let delta = Self.renamedSlice(from: old, to: next) { renamed.append(contentsOf: delta) } else { structural = true }
        }
        if structural { publish(renamed: nil) } else if !renamed.isEmpty { publish(renamed: renamed) }
    }

    private func refreshLazy() {
        lazyDirty = false
        guard let current = lazyStores?() else { return }
        var nextListed: [WorkspaceModel] = [], nextHosts: [ObjectIdentifier: String] = [:], nextSlices: [[Place]] = [], nextIndex: [String: Int] = [:]
        for (store, host) in current {
            for ws in store.workspaces {
                nextIndex[ws.id] = nextListed.count; nextListed.append(ws)
                if let host { nextHosts[ObjectIdentifier(ws)] = host }
                nextSlices.append(Self.places(of: ws, host: host, titles: titles))
            }
        }
        let renamed = Self.renamed(from: slices, to: nextSlices)
        listed = nextListed; hosts = nextHosts; slices = nextSlices; lazySliceIndex = nextIndex
        if let renamed, renamed.isEmpty { return }
        publish(renamed: renamed)
    }

    /// Keeps ``places`` on `workspaces` (every machine's workspaces, each with its machine's name when it
    /// is not this Mac), named by `titles`, observed: nothing polls. The list is observed without reading
    /// any workspace's fields, and each workspace's places are their own observation, so a change in one
    /// workspace names that workspace again and a list change names only the workspaces new to it.
    /// Stops when `workspaces` answers nil (the App is gone) or the next call replaces it.
    public func follow(_ workspaces: @escaping @MainActor () -> [(WorkspaceModel, host: String?)]?, titles: Titles) {
        watch?.cancel()
        observed?.cancelAll()
        self.titles = titles
        followGeneration &+= 1
        let generation = followGeneration
        let observed = ObservedItems<WorkspaceModel, [Place]>(
            item: { [weak self] workspace in self?.places(of: workspace) }, same: { $0 == $1 },
            changedItem: { [weak self] change in self?.itemChanged(change, generation: generation) })
        self.observed = observed
        // task-owner: the App's AgentPaneAttentionTabs (one per app); ends when `workspaces` answers nil or on the next follow
        watch = Task { [weak self] in
            for await trigger in ObservationStream({ ObservationTrigger(workspaces()) }) {
                guard let next = trigger.value, let self, self.followGeneration == generation else {
                    observed.cancelAll()
                    return
                }
                var hosts: [ObjectIdentifier: String] = [:]
                for (workspace, host) in next { if let host { hosts[ObjectIdentifier(workspace)] = host } }
                self.hosts = hosts
                listed = next.map(\.0)
                settle()
            }
        }
    }

    /// One workspace's places changed: replaces only that workspace's slice in O(1) without scanning,
    /// hashing or re-comparing the untouched workspaces. Falls back to ``settle()`` only when an id
    /// appears at more than one position or the recorded position no longer holds `change.old`.
    private func itemChanged(_ change: ObservedItems<WorkspaceModel, [Place]>.Change, generation: UInt64) {
        guard generation == followGeneration, let observed else { return }
        guard observed.listsEachIDOnce, slices.indices.contains(change.position),
              slices[change.position] == change.old else {
            settle()
            return
        }
        slices[change.position] = change.new
        publish(renamed: Self.renamedSlice(from: change.old, to: change.new))
    }

    /// The listed workspaces' places now (called on first load or when the workspace list/hosts
    /// changed): only workspaces new to the list are named (their own observations keep the rest),
    /// and the pages are owed a push when a slice changed.
    private func settle() {
        guard let observed else { return }
        // By object and machine name: a workspace whose machine is renamed is named again, no other.
        let slices = observed.items(for: listed, id: { workspace in
            let key = ObjectIdentifier(workspace)
            return hosts[key].map { "\(key)\t\($0)" } ?? "\(key)"
        })
        let renamed = Self.renamed(from: self.slices, to: slices)
        if let renamed, renamed.isEmpty { return }
        self.slices = slices
        publish(renamed: renamed)
    }

    /// Invalidates ``joined``, patches ``byID`` in place for unique renamed places, and schedules each
    /// tracked page's push.
    private func publish(renamed: [Place]?) {
        joined = nil
        if let renamed, byID != nil, !renamed.contains(where: { listedTwice.contains($0.id) }) {
            for place in renamed where byID?[place.id] != nil { byID?[place.id] = place }
        } else {
            byID = nil
        }
        for view in views.allObjects {
            owed[ObjectIdentifier(view), default: .wholeList].note(renamed: renamed)
            view.shownPushes.push("linkPlaces", to: view) { [weak self] in self?.send(to: $0) }
        }
    }

    /// The places of `new` whose title, host or workspace name differ from `old`'s, when the two
    /// lists hold the same places in the same order; nil when a place came, went or moved.
    static func renamed(from old: [[Place]], to new: [[Place]]) -> [Place]? {
        guard old.count == new.count else { return nil }
        var renamed: [Place] = []
        for (before, after) in zip(old, new) where before != after {
            guard let sliceRenamed = renamedSlice(from: before, to: after) else { return nil }
            renamed.append(contentsOf: sliceRenamed)
        }
        return renamed
    }

    /// The places of `after` whose title, host or workspace name differ from `before`'s, when both
    /// slices hold the same ids and kinds in the same order; nil when a place came, went or moved.
    private static func renamedSlice(from before: [Place], to after: [Place]) -> [Place]? {
        guard before.count == after.count else { return nil }
        var renamed: [Place] = []
        for (was, now) in zip(before, after) where was != now {
            guard was.id == now.id, was.kind == now.kind else { return nil }
            renamed.append(now)
        }
        return renamed
    }

    /// One listed workspace's places, by the titles ``follow(_:titles:)`` was given.
    private func places(of workspace: WorkspaceModel) -> [Place] {
        Self.places(of: workspace, host: hosts[ObjectIdentifier(workspace)], titles: titles)
    }

    /// The places of `workspace` on machine `host`, named by `titles`: the workspace by its shown name, a
    /// pane by its name or the tab it opens on, a tab by its shown title. An item with no resource id (an
    /// older daemon) or no name names no link and is left out.
    static func places(of workspace: WorkspaceModel, host: String?, titles: Titles = .records) -> [Place] {
        var places: [Place] = []
        let tabTitle = titles.tabs()
        let name = titles.workspace(workspace)
        if let id = workspace.resourceID?.rawValue, !name.isEmpty {
            places.append(Place(id: id, kind: .workspace, title: name, host: host))
        }
        for pane in workspace.screens.flatMap(\.panes) {
            let title = pane.name.flatMap { $0.isEmpty ? nil : $0 } ?? Self.frontTab(of: pane).map { tabTitle(workspace, $0) } ?? ""
            if let id = pane.resourceID?.rawValue, !title.isEmpty {
                places.append(Place(id: id, kind: .pane, title: title, host: host, workspace: name))
            }
            for tab in pane.tabs {
                guard let id = tab.resourceID?.rawValue else { continue }
                let title = tabTitle(workspace, tab)
                if !title.isEmpty { places.append(Place(id: id, kind: .tab, title: title, host: host, workspace: name)) }
            }
            if places.count >= maximumPlaces { break }
        }
        return places
    }

    /// The tab `pane` opens on (the daemon's default), else its first.
    fileprivate static func frontTab(of pane: PaneModel) -> TabModel? {
        pane.tabs.enumerated().first { $0.offset == pane.defaultTabIndex }?.element ?? pane.tabs.first
    }

    /// The list, read now, as a page host event; `view` then also gets every change.
    func event(for view: AgentPaneView) -> AgentPageEvent {
        add(view)
        return .linkPlaces(places)
    }

    /// Pushes the list, read now, to `view`'s page; `view` then also gets every change.
    func push(to view: AgentPaneView) {
        add(view)
        sendWhole(to: view)
    }

    /// `view` has the whole list as of now and gets every change from here.
    private func add(_ view: AgentPaneView) {
        views.add(view)
        owed[ObjectIdentifier(view)] = .current
    }

    /// What `view` is owed since its last push: the renamed places, or the whole list.
    private func send(to view: AgentPaneView) {
        let key = ObjectIdentifier(view)
        let due = owed[key] ?? .wholeList
        if due.whole { return sendWhole(to: view) }
        owed[key] = .current
        guard let changed = changedPlaces(due.changed), !changed.isEmpty else { return }
        let event = AgentPageEvent.linkPlacesChanged(changed)
        view.deliver([event], scripts: ["window.cmuxAcpmuxBridge?.applyLinkPlacesChanged?.(\(event.value.compactText));"])
    }

    private func sendWhole(to view: AgentPaneView) {
        owed[ObjectIdentifier(view)] = .current
        // A page gone since keeps no debt (an identifier is only reused by a page added anew).
        owed = owed.filter { key, _ in views.allObjects.contains { ObjectIdentifier($0) == key } }
        let event = AgentPageEvent.linkPlaces(places)
        view.deliver([event], scripts: ["window.cmuxAcpmuxBridge?.applyLinkPlaces?.(\(event.value.compactText));"])
    }

    /// The places listed now under `ids` (a place past ``maximumPlaces`` no page holds is left out).
    func changedPlaces(_ ids: Set<String>) -> [Place]? {
        if byID == nil {
            var index: [String: Place] = [:]
            var twice: Set<String> = []
            for place in places {
                if index.updateValue(place, forKey: place.id) != nil { twice.insert(place.id) }
            }
            byID = index
            listedTwice = twice
        }
        return byID.map { index in ids.compactMap { index[$0] } }
    }
}

extension AgentPageEvent {
    /// The places a cmux link can name (`linkPlaces`): `[{id, kind, title, host?, workspace?}]`.
    static func linkPlaces(_ places: [AgentPaneLinkPlaces.Place]) -> AgentPageEvent {
        AgentPageEvent(kind: "linkPlaces", value: .array(places.map(\.json)))
    }

    /// Places renamed since the page's last push (`linkPlacesChanged`), in the same shape: the page
    /// updates the places it holds and keeps every other one.
    static func linkPlacesChanged(_ places: [AgentPaneLinkPlaces.Place]) -> AgentPageEvent {
        AgentPageEvent(kind: "linkPlacesChanged", value: .array(places.map(\.json)))
    }
}
