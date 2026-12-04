import CmuxNextCompat
public import CmuxNextDaemon
import CmuxNextSettings
import CmuxNextWakeups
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
/// Each workspace has its own observation (PATTERNS.md targeted observation): a title change in one
/// workspace (an agent's title spinner) names that workspace's places only, and the list is joined when a
/// page reads it. One observation over every workspace named every tab of the session again on each change,
/// under tracking: ~85% of the NIGHTLY 85b099928a8a main thread.
///
/// A workspace's observation only marks its places stale: they are named again when a page reads the list
/// (a push to a page someone sees, a page's load), never on the change itself. A workspace's shown name and
/// its tabs' titles read app-wide state (window selection, New Tab pages, Cloud-fronted chats, subagent
/// names, settings), so one write of such state ends every workspace's observation at once. Each one named
/// its workspace again at once, and observed again: in a session of about 1,200 workspaces that was 13% of
/// the main thread's busy time, and single stalls past one second, with no page reading the result. Now
/// such a write costs one stale mark per workspace, once (a stale workspace is not observed until it is
/// named again), and the naming waits for a reader. That reader names the stale workspaces by their marks,
/// with no walk of the list, and only those whose places a page holds (the first ``maximumPlaces``).
@MainActor
public final class AgentPaneLinkPlaces {
    /// The App's list is ``AgentPaneAttentionTabs/places``; a test may use its own.
    public init() {}

    /// The places, in the order the App walked them (local machine first), at most ``maximumPlaces``:
    /// the workspaces' lists, joined on the first read after a change. Names the stale workspaces first.
    public var places: [Place] {
        refresh()
        if let joined { return joined }
        holdNamed()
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
    /// Counts the calls of ``follow(_:titles:)``: the watch of an earlier call changes nothing.
    private var follows: UInt64 = 0
    /// Each listed workspace's places as named last, by object (two machines' workspaces may share an id).
    private var named: [ObjectIdentifier: Named] = [:]
    /// The namings whose observation fired since they were made, by generation, and whether a hop to owe the
    /// pages a push is on its way. Written inside the mutation that ends the observation.
    private nonisolated let stale = Mutex<Stale>(Stale())
    /// The generation of the last naming made.
    private var lastGeneration: UInt64 = 0
    /// The list changed since ``slices`` were made from it.
    private var listChanged = false
    /// The workspaces listed last, in order, and the machine name of each (nil for this Mac).
    private var listed: [WorkspaceModel] = []
    private var hosts: [ObjectIdentifier: String] = [:]
    /// Each listed workspace's index in ``listed`` and ``slices``, and the workspace of each current naming's
    /// generation: a fired generation finds its slice without a walk.
    private var position: [ObjectIdentifier: Int] = [:]
    private var byGeneration: [UInt64: ObjectIdentifier] = [:]
    /// How many slices start inside the first ``maximumPlaces`` places (counted at the last join); nil after a
    /// change of the list or of a slice's places, until the next join counts them.
    private var heldSlices: Int?
    /// Stale workspaces past ``heldSlices``, not named again: no page holds their places.
    private var deferred: Set<ObjectIdentifier> = []
    private var titles = Titles.records

    /// One workspace's places, as named for its machine name `host`, and the generation of that naming.
    @MainActor private final class Named {
        weak var model: WorkspaceModel?
        let host: String?
        let generation: UInt64
        var places: [Place] = []
        /// The observation of what the naming read: it fires once, and is not armed again.
        let tracking = SingleArmedTracking()

        init(model: WorkspaceModel, host: String?, generation: UInt64) {
            self.model = model
            self.host = host
            self.generation = generation
        }
    }

    private nonisolated struct Stale: Sendable {
        var generations: Set<UInt64> = []
        var hopping = false
    }

    /// Most places one push carries (the page keeps as many, `MAX_PLACES`).
    public static let maximumPlaces = 4_096

    /// Keeps ``places`` on `workspaces` (every machine's workspaces, each with its machine's name when it
    /// is not this Mac), named by `titles`, observed: nothing polls. The list is observed without reading
    /// any workspace's fields, and each workspace's places are their own observation, so a change in one
    /// workspace names that workspace again (at the next read) and a list change names only the workspaces
    /// new to it. Stops when `workspaces` answers nil (the App is gone) or the next call replaces it.
    public func follow(_ workspaces: @escaping @MainActor () -> [(WorkspaceModel, host: String?)]?, titles: Titles) {
        watch?.cancel()
        follows &+= 1
        let current = follows
        self.titles = titles
        // An earlier call's observations may still fire: their generations name no naming made from here.
        named = [:]
        listed = []
        hosts = [:]
        listChanged = true
        // task-owner: the App's AgentPaneAttentionTabs (one per app); ends when `workspaces` answers nil or on the next follow
        watch = Task { [weak self] in
            for await trigger in ObservationStream({ ObservationTrigger(workspaces()) }) {
                guard let self, self.follows == current else { return }
                guard let next = trigger.value else {
                    named = [:]
                    return
                }
                var hosts: [ObjectIdentifier: String] = [:]
                for (workspace, host) in next { if let host { hosts[ObjectIdentifier(workspace)] = host } }
                self.hosts = hosts
                listed = next.map(\.0)
                listChanged = true
                // Only the workspaces new to the list are named here: a list change (a workspace made or closed) never
                // names the stale ones, which wait for a reader.
                if refresh(namingStale: false) { owePushes() }
            }
        }
    }

    /// Brings ``slices`` up to date: after a list change, ``relist(naming:)``; else, with `namingStale`, names each
    /// workspace whose observation fired since its naming, found by its generation (no walk of the list). A stale
    /// workspace whose places start past what a page holds (``maximumPlaces``) stays stale until a join reaches it
    /// (``holdNamed()``): no page shows it. Notes what each page is owed and answers whether the places changed.
    /// Costs one lock when nothing changed, else the stale workspaces a page holds.
    @discardableResult
    private func refresh(namingStale: Bool = true) -> Bool {
        var fired: Set<UInt64> = []
        if namingStale {
            fired = stale.withLock { stale in
                defer { stale.generations.removeAll() }
                return stale.generations
            }
        }
        if listChanged { return relist(naming: fired) }
        guard !fired.isEmpty else { return false }
        ObservationWork.visited(fired.count, "AgentPaneLinkPlaces.refresh")
        var was: [[Place]] = [], now: [[Place]] = []
        for generation in fired {
            guard let key = byGeneration.removeValue(forKey: generation), let index = position[key], index < slices.count,
                  let old = named[key], let model = old.model else { continue }
            if let held = heldSlices, index >= held { deferred.insert(key); continue }
            let naming = name(model, host: old.host)
            named[key] = naming
            guard naming.places != slices[index] else { continue }
            was.append(slices[index])
            now.append(naming.places)
            slices[index] = naming.places
        }
        guard !now.isEmpty else { return false }
        changed(renamed: Self.renamed(from: was, to: now))
        return true
    }

    /// Makes ``slices`` from the list again: names each workspace new to it (or listed under another machine name)
    /// and each one in `fired`, keeps every other naming (a deferred one stays stale). The list itself is the walk.
    private func relist(naming fired: Set<UInt64>) -> Bool {
        listChanged = false
        ObservationWork.visited(listed.count, "AgentPaneLinkPlaces.relist")
        var next: [[Place]] = [], kept: [ObjectIdentifier: Named] = [:], positions: [ObjectIdentifier: Int] = [:]
        next.reserveCapacity(listed.count)
        kept.reserveCapacity(listed.count)
        positions.reserveCapacity(listed.count)
        for workspace in listed {
            let key = ObjectIdentifier(workspace), host = hosts[key]
            let naming: Named
            if let was = named[key], was.model === workspace, was.host == host, deferred.contains(key) || !fired.contains(was.generation) {
                naming = was
            } else {
                naming = name(workspace, host: host)
                deferred.remove(key)
            }
            positions[key] = next.count
            kept[key] = naming
            next.append(naming.places)
        }
        named = kept
        position = positions
        deferred.formIntersection(kept.keys)
        byGeneration = [:]
        for (key, naming) in kept where !deferred.contains(key) { byGeneration[naming.generation] = key }
        heldSlices = nil
        guard next != slices else { return false }
        let renamed = Self.renamed(from: slices, to: next)
        slices = next
        changed(renamed: renamed)
        return true
    }

    /// The places changed: `renamed` the renamed ones, nil for a change that adds, drops or moves places. Notes
    /// what each page is owed.
    private func changed(renamed: [Place]?) {
        joined = nil
        if renamed == nil { heldSlices = nil }
        if let renamed, byID != nil, !renamed.contains(where: { listedTwice.contains($0.id) }) {
            for place in renamed where byID?[place.id] != nil { byID?[place.id] = place }
        } else {
            byID = nil
        }
        for view in views.allObjects { owed[ObjectIdentifier(view), default: .wholeList].note(renamed: renamed) }
    }

    /// Counts the workspaces whose places start inside the first ``maximumPlaces`` (what a page holds), naming each
    /// deferred one among them first. Runs before a join, which reads as many places.
    private func holdNamed() {
        var count = 0, index = 0, was: [[Place]] = [], now: [[Place]] = []
        while index < slices.count, index < listed.count, count < Self.maximumPlaces {
            let key = ObjectIdentifier(listed[index])
            if !deferred.isEmpty, deferred.remove(key) != nil, let old = named[key], let model = old.model {
                let naming = name(model, host: old.host)
                named[key] = naming
                if naming.places != slices[index] {
                    was.append(slices[index])
                    now.append(naming.places)
                    slices[index] = naming.places
                }
            }
            count += slices[index].count
            index += 1
        }
        ObservationWork.visited(index, "AgentPaneLinkPlaces.join")
        if !now.isEmpty { changed(renamed: Self.renamed(from: was, to: now)) }
        heldSlices = index
    }

    /// Names `workspace`'s places now, observed once: a change of anything the naming read marks this naming
    /// stale and owes the pages a push (whose send names it again, ``refresh(namingStale:)``). Nothing is named
    /// inside the change, and a stale naming is not observed again until it is named again.
    private func name(_ workspace: WorkspaceModel, host: String?) -> Named {
        lastGeneration &+= 1
        let generation = lastGeneration, titles = self.titles
        let naming = Named(model: workspace, host: host, generation: generation)
        byGeneration[generation] = ObjectIdentifier(workspace)
        naming.places = naming.tracking.track(shape: []) {
            Self.places(of: workspace, host: host, titles: titles)
        } onChange: { [weak self] in self?.markStale(generation) }
        return naming
    }

    /// Naming `generation`'s observation fired, inside the write: marks it stale and, once per burst of such
    /// writes, owes the pages a push on the main queue's next turn. Names nothing.
    private nonisolated func markStale(_ generation: UInt64) {
        let hop = stale.withLock { stale in
            stale.generations.insert(generation)
            defer { stale.hopping = true }
            return !stale.hopping
        }
        guard hop else { return }
        MainDelivery().later { [weak self] in
            guard let self else { return }
            stale.withLock { $0.hopping = false }
            owePushes()
        }
    }

    /// Owes every page a push: each runs on a later turn and only while its page is seen
    /// (``AgentPaneShownPushes``), names what went stale and sends what changed.
    private func owePushes() {
        for view in views.allObjects {
            view.shownPushes.push("linkPlaces", to: view) { [weak self] in self?.send(to: $0) }
        }
    }

    /// The list, read now, as a page host event; `view` then also gets every change.
    func event(for view: AgentPaneView) -> AgentPageEvent {
        let list = places
        add(view)
        return .linkPlaces(list)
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
        // Names what went stale first: that notes what each page is owed, this one's too. After a change of the list
        // or of a slice's size, a deferred workspace may be in what the page holds again: named before the debt is read.
        refresh()
        if heldSlices == nil, !deferred.isEmpty { holdNamed() }
        let key = ObjectIdentifier(view)
        let due = owed[key] ?? .wholeList
        if due.whole { return sendWhole(to: view) }
        owed[key] = .current
        guard let changed = changedPlaces(due.changed), !changed.isEmpty else { return }
        let event = AgentPageEvent.linkPlacesChanged(changed)
        view.deliver([event], scripts: ["window.cmuxAcpmuxBridge?.applyLinkPlacesChanged?.(\(event.value.compactText));"])
    }

    private func sendWhole(to view: AgentPaneView) {
        let list = places // names what went stale first, which notes what each page is owed
        owed[ObjectIdentifier(view)] = .current
        // A page gone since keeps no debt (an identifier is only reused by a page added anew).
        owed = owed.filter { key, _ in views.allObjects.contains { ObjectIdentifier($0) == key } }
        let event = AgentPageEvent.linkPlaces(list)
        view.deliver([event], scripts: ["window.cmuxAcpmuxBridge?.applyLinkPlaces?.(\(event.value.compactText));"])
    }

    /// The places listed now under `ids` (a place past ``maximumPlaces`` no page holds is left out).
    func changedPlaces(_ ids: Set<String>) -> [Place]? {
        refresh()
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
