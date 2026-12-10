import Foundation
import CmuxMobileModel

/// Applies daemon workspace events off the main actor. The daemon's raw rows
/// remain JSON because the iOS projection intentionally flattens a different
/// subset of the desktop tree. A delta decodes only its affected row and then
/// replaces that row in the published `DaemonTree`.
public actor WorkspaceProjection {
    public struct Update: Sendable {
        public var tree: DaemonTree
        public var changedWorkspaceIDs: Set<String>
        /// True when membership/order changed and callers should refresh the
        /// sidebar's structure as well as the changed rows.
        public var topology: Bool
        /// The rows of `changedWorkspaceIDs` as `tree` holds them, when the projection read them
        /// out (a run of events: `Batch`). Nil: find them in `tree`.
        public var changedRows: ChangedRows?
        /// A progressive read's rows the list does not show yet: each is held past a row that has
        /// not come (`places`). Empty outside one, and for most of one.
        public var hidden: Set<String> = []

        public init(tree: DaemonTree, changedWorkspaceIDs: Set<String>, topology: Bool = false) {
            self.tree = tree
            self.changedWorkspaceIDs = changedWorkspaceIDs
            self.topology = topology
        }
    }

    /// A publication's changed rows, read where the projection's index says they are. Finding
    /// them on the main thread was a pass over every row of the Mac for each frame's handful: the
    /// store's rows, the Feed's statuses and its places each made one, 10,000 rows a pass.
    public struct ChangedRows: Sendable {
        /// Rows of `tree.workspaces`.
        public var listed: [Workspace] = []
        /// Rows of `tree.homeWorkspaces`.
        public var home: [Workspace] = []
        public var all: [Workspace] { home.isEmpty ? listed : listed + home }
    }

    public enum ProjectionError: Error, Equatable, Sendable {
        /// The event cannot be safely applied (missing entity, unknown handle,
        /// or a revision gap); caller must issue a full list-workspaces.
        case needsSnapshot
        case malformedSnapshot
    }

    /// One of the Mac's rows as the projection indexes it. The row itself (the Mac's JSON
    /// object) is in `raw`: in memory while deltas name it, else on disk.
    fileprivate struct Row {
        var key: String
        var handle: Int?
        var isHome: Bool

        init(_ value: [String: Any]) {
            key = WorkspaceProjection.rowKey(value)
            handle = value["id"] as? Int
            isHome = DaemonTree.isHomeRow(value)
        }
    }

    private struct RowMetadata {
        var tabs: Set<String>
        var surfaces: Set<Int>
        var groups: Set<String>
        /// Each agent tab's acpmux session, by surface (`conversation.agent_session`).
        var sessions: [Int: String]
    }

    /// Where a workspace sits in the published tree.
    private struct TreeSlot {
        var home: Bool
        var index: Int
    }

    private var rows: [Row] = []
    /// The Mac's rows by key (`WorkspaceRawRows`): the ones used last in memory, the rest on disk.
    private let raw: WorkspaceRawRows
    private var tree: DaemonTree?
    private var macID = ""
    private var agents = AgentStates()
    private var activity: [Int: Date] = [:]
    private var revision: Int?
    private var registryID: String?
    private var arrangement: SidebarArrangement?
    private var metadata: [String: RowMetadata] = [:]
    private var removedMetadata: [String: RowMetadata] = [:]
    private var surfaceRows: [Int: Int] = [:]
    /// Row positions by key and by daemon handle (the first row with it), so a
    /// delta finds its row without reading the list.
    private var keyRows: [String: Int] = [:]
    private var handleRows: [Int: Int] = [:]
    /// Each acpmux session's surfaces, with how many rows list each one: an
    /// ask's change finds its tabs without reading every row.
    private var sessionSurfaces: [String: [Int: Int]] = [:]
    /// Each workspace's place in `tree`, rebuilt when its order changes.
    private var treeSlots: [String: TreeSlot] = [:]
    /// The rows' order or membership changed since the tree was last ordered.
    private var rowsReordered = false
    /// Rows read by whole-list passes (list scans, index rebuilds, reorders,
    /// the arrangement) since this projection was made: the work a delta adds
    /// beyond its own row. `WorkspaceProjectionCostTests` holds a one-row
    /// delta's share of it the same at 1,000 workspaces as at 200.
    private(set) var scannedRows = 0
    /// What this projection holds of the daemon's tree, sent back as `known`
    /// (`list-workspaces-known-v1`): the identity and revisions of the last
    /// whole list that carried a `tree_revision`. Nil until one did.
    public private(set) var known: KnownTree?
    /// Rosters written (`updateAgents`; tests: which line wrote to this projection).
    private(set) var rosterWrites = 0
    /// The tree shows the places, pins and groups the list before it had (a bind's first list, read
    /// before the Mac's arrangement), so a row the daemon adds or moves until the arrangement comes
    /// keeps them too.
    private var keepsPreviousPlaces = false

    // MARK: Progressive list (a long list live from its first page)

    /// The rule of the read under way (`ProgressiveRule`); nil outside one.
    private var progressive: ProgressiveRule?
    /// The events the rule said to keep for a row that has not come yet, by token.
    private var keptDeltas: [UInt64: DaemonTreeDelta] = [:]
    private var nextToken: UInt64 = 1
    /// The Mac's list as a progressive read knows it, place by place: -1 for a row held (they are
    /// `rows`, in this order), or the snapshot position of a row whose page has not come. An event's
    /// index is a place here, so a row the Mac adds or moves goes exactly where the Mac put it. A
    /// row that an event brought or closed before its page leaves its snapshot place behind until
    /// that page comes (`ghosts`).
    private var places: [Int32] = []
    /// The first place whose row has not come: the rows before it are the Mac's first rows, in
    /// its order, and they are the rows the list shows. `places.count` when every row came.
    private var firstGap = 0
    /// Snapshot places whose row is held or closed already (their pages have not come).
    private var ghosts = 0
    /// An event put a row past the first gap while a ghost stood: its place among the rows there
    /// may be off by the ghosts before it. The list that ends the read sets it right.
    public private(set) var progressiveOrderUncertain = false
    /// Titles set on tabs of rows that have not come yet, by surface.
    private var keptTitles: [Int: String] = [:]
    /// Whether a progressive read is under way (tests).
    var isProgressive: Bool { progressive != nil }

    public init() {
        raw = WorkspaceRawRows()
    }

    /// `rawLimit` raw rows stay in memory and the rest go to a file in `rawDirectory`, kept by `rawDisk` (nil:
    /// what the developer switch says) (tests).
    init(rawLimit: Int, rawDirectory: URL?, rawDisk: WorkspaceRowDisk.Kind? = nil) {
        raw = WorkspaceRawRows(limit: rawLimit, directory: rawDirectory, busySeconds: 0, disk: rawDisk)
    }

    /// The Mac's rows in memory and on disk (tests).
    var rawCounts: (memory: Int, disk: Int) { raw.counts }

    /// Replaces the raw snapshot after a reconnect or an event gap. Parsing
    /// happens on this actor's executor, never on the main actor.
    @discardableResult
    public func reset(snapshot: Data, macID: String, previous: [Workspace] = [], agents: AgentStates = AgentStates(),
                      activity: [Int: Date] = [:], arrangement: SidebarArrangement? = nil) throws -> DaemonTree {
        guard let object = try? JSONSerialization.jsonObject(with: snapshot) as? [String: Any] else {
            throw ProjectionError.malformedSnapshot
        }
        let data = object["data"] as? [String: Any] ?? object
        guard let values = data["workspaces"] as? [Any] else { throw ProjectionError.malformedSnapshot }
        // A whole list ends a progressive read.
        progressive = nil
        places = []
        firstGap = 0
        ghosts = 0
        progressiveOrderUncertain = false
        keptDeltas = [:]
        keptTitles = [:]
        var nextRows: [Row] = []
        var rowValues: [(key: String, value: [String: Any])] = []
        nextRows.reserveCapacity(values.count)
        rowValues.reserveCapacity(values.count)
        for value in values {
            guard let object = value as? [String: Any] else { continue }
            let row = Row(object)
            nextRows.append(row)
            rowValues.append((row.key, object))
        }
        guard nextRows.count == values.count,
              nextRows.allSatisfy({ !$0.key.isEmpty }),
              Set(nextRows.map(\.key)).count == nextRows.count else { throw ProjectionError.malformedSnapshot }
        var parsed = try DaemonTree(reply: snapshot, macID: macID, previous: previous, agents: agents, activity: activity)
        keepsPreviousPlaces = parsed.apply(arrangement, keeping: previous)
        rows = nextRows
        metadata = [:]
        sessionSurfaces = [:]
        for row in rowValues { setMetadata(Self.metadata(for: row.value), for: row.key) }
        raw.reset(rowValues)
        removedMetadata = [:]
        rebuildRowIndexes()
        rowsReordered = false
        rebuildTreeSlots(parsed)
        self.macID = macID
        self.agents = agents
        self.activity = activity
        self.arrangement = arrangement
        revision = data["workspace_revision"] as? Int
        registryID = data["registry_id"] as? String
        known = KnownTree(data)
        self.tree = parsed
        return parsed
    }

    /// Starts a progressive read from the rows of a snapshot's first page (`snapshot`: those rows
    /// as a tree): the rows are live from here, and each later page comes through
    /// ``appendPage(_:)``. Nil where the rule is not built in (no FFI): the list is read as before.
    public func beginProgressive(snapshot: Data, macID: String, total: Int, previous: [Workspace] = [], agents: AgentStates = AgentStates(),
                                 activity: [Int: Date] = [:], arrangement: SidebarArrangement? = nil) throws -> DaemonTree? {
        guard let rule = ProgressiveRule.make() else { return nil }
        let first = try reset(snapshot: snapshot, macID: macID, previous: previous, agents: agents, activity: activity,
                              arrangement: arrangement)
        // Part of the list: it holds no revision to send back as `known`.
        known = nil
        _ = rule.page(rows.compactMap(\.handle))
        progressive = rule
        places = Array(repeating: -1, count: rows.count) + (rows.count..<max(total, rows.count)).map { Int32(clamping: $0) }
        firstGap = rows.count
        ghosts = 0
        progressiveOrderUncertain = false
        nextToken = 1
        return first
    }

    /// The next page of a progressive read: each row the rule takes goes into the first gap (its
    /// snapshot place, the Mac's place for it now), brought up to date first (the newer whole row
    /// kept for it, then the events kept for it in order, then a kept title). A row the phone holds
    /// already, or one the Mac closed since the snapshot, is skipped and its place closes. Nil
    /// when the page showed no new row.
    public func appendPage(_ page: [[String: Any]]) throws -> Update? {
        guard let rule = progressive else { return nil }
        let handles: [Int] = page.map { $0["id"] as? Int ?? -1 }
        let answers = rule.page(handles)
        let shownBefore = firstGap
        var added = Set<String>()
        for (value, answer) in zip(page, answers) {
            guard firstGap < places.count else {
                // More rows than the snapshot said: after the rest.
                if answer.take, let key = take(value, answer, at: rows.count) {
                    added.insert(key)
                    places.append(-1)
                    firstGap = places.count
                }
                continue
            }
            if answer.take, let key = take(value, answer, at: firstGap) {
                added.insert(key)
                places[firstGap] = -1
            } else {
                places.remove(at: firstGap)
                ghosts = max(0, ghosts - 1)
            }
            while firstGap < places.count, places[firstGap] < 0 { firstGap += 1 }
        }
        // Rows held past the gap that the page closed show now.
        if firstGap > shownBefore {
            for row in rows[min(shownBefore, rows.count)..<min(firstGap, rows.count)] { added.insert(row.key) }
        }
        guard !added.isEmpty else { return nil }
        rebuildRowIndexes()
        return stamped(try publish(changed: added, topology: true))
    }

    /// Ends a progressive read whose catch-up the Mac could not answer, keeping the rows as they
    /// are (each is current: the events were applied as they came). `whole`: the rows are the
    /// Mac's whole list in its order (every snapshot place filled, no row placed by guess); when
    /// false the caller reads the list as a read that was not progressive does.
    public func endProgressive() throws -> (update: Update?, whole: Bool) {
        guard let rule = progressive else { return (nil, false) }
        var whole = firstGap == places.count && !progressiveOrderUncertain
        var added = Set<String>()
        for (_, answer) in rule.promoteAll() where answer.take {
            // A row with no place: after the rest, which is a guess.
            if let key = take(nil, answer, at: rows.count) { added.insert(key) }
            whole = false
        }
        progressive = nil
        keptDeltas = [:]
        keptTitles = [:]
        places = []
        firstGap = 0
        guard !added.isEmpty else { return (nil, whole) }
        rebuildRowIndexes()
        return (try publish(changed: added, topology: true), whole)
    }

    /// The rows a progressive read holds past its first gap.
    private var hiddenKeys: Set<String> {
        guard progressive != nil, firstGap < rows.count else { return [] }
        return Set(rows[firstGap...].map(\.key))
    }

    private func stamped(_ update: Update?) -> Update? {
        guard var update, progressive != nil else { return update }
        update.hidden = hiddenKeys
        return update
    }

    /// How many rows are held before `place`.
    private func rowsBefore(_ place: Int) -> Int {
        guard place > firstGap else { return place }
        var count = firstGap
        for index in firstGap..<min(place, places.count) where places[index] < 0 { count += 1 }
        return count
    }

    /// The place of the held row at `row`.
    private func place(ofRow row: Int) -> Int? {
        if row < firstGap { return row }
        var count = firstGap
        for index in firstGap..<places.count where places[index] < 0 {
            if count == row { return index }
            count += 1
        }
        return nil
    }

    /// Mirrors a workspace event the rule applies in `places`, and gives the event with its index
    /// among the rows held (the Mac's index counts the rows that have not come too).
    private func placed(_ delta: DaemonTreeDelta, held: Int?) -> DaemonTreeDelta {
        var delta = delta
        if delta.kind == .workspaceClosed {
            if let held, let place = place(ofRow: held) {
                places.remove(at: place)
                if place < firstGap { firstGap -= 1 }
            }
            return delta
        }
        let moves = delta.kind == .workspaceMoved && delta.index != nil
        guard held == nil ? (delta.kind == .workspaceAdded || delta.kind == .workspaceMoved) : moves else { return delta }
        if let held {
            guard let place = place(ofRow: held) else { return delta }
            places.remove(at: place)
            if place < firstGap { firstGap -= 1 }
        } else if delta.kind == .workspaceMoved {
            // In the snapshot, at a place whose page has not come.
            ghosts += 1
        }
        let target = min(max(delta.index ?? places.count, 0), places.count)
        if target > firstGap, ghosts > 0 { progressiveOrderUncertain = true }
        delta.index = rowsBefore(target)
        places.insert(-1, at: target)
        if target <= firstGap { firstGap += 1 }
        return delta
    }

    /// What the rule counts (logs).
    public var progressiveSummary: String {
        guard let progressive else { return "" }
        return "\(progressive.summary) shown=\(firstGap) held=\(rows.count) places=\(places.count) ghosts=\(ghosts) uncertain=\(progressiveOrderUncertain)"
    }

    /// Takes one row into the rows held: `value` (a page's row, or nil for a row only an event
    /// brought), replaced by its kept base, with its kept events replayed. Its key, or nil.
    private func take(_ value: [String: Any]?, _ answer: ProgressiveRule.PageRow, at index: Int) -> String? {
        var value = value
        if let base = answer.base, let entity = keptDeltas.removeValue(forKey: base)?.entity.flatMap(Self.object) { value = entity }
        for token in answer.replay {
            guard let delta = keptDeltas.removeValue(forKey: token), var row = value else { continue }
            // An event that no longer fits the row changes nothing: the catch-up after the last page brings the row.
            if (try? patchNested(delta, in: &row, entity: delta.entity.flatMap(Self.object))) != nil { value = row }
        }
        guard var row = value else { return nil }
        if !keptTitles.isEmpty {
            for tab in Self.tabs(row) {
                guard let surface = tab["surface"] as? Int, let title = keptTitles.removeValue(forKey: surface) else { continue }
                Self.setTitle(&row, surface: surface, title: title)
            }
        }
        let entry = Row(row)
        guard !entry.key.isEmpty, keyRows[entry.key] == nil, !rows.contains(where: { $0.key == entry.key }) else { return nil }
        rows.insert(entry, at: min(max(index, 0), rows.count))
        raw.set(row, for: entry.key)
        setMetadata(Self.metadata(for: row), for: entry.key)
        return entry.key
    }

    /// The held tree in `arrangement`, after a list the daemon answered
    /// `unchanged` (the tree is current; only the order or pins were read
    /// again). Nil when the tree already has that arrangement.
    public func rearrange(_ arrangement: SidebarArrangement?) -> DaemonTree? {
        guard var current = tree, arrangement != self.arrangement else { return nil }
        self.arrangement = arrangement
        keepsPreviousPlaces = false
        reorder(&current)
        current.apply(arrangement)
        rowsReordered = false
        rebuildTreeSlots(current)
        tree = current
        return current
    }

    /// Applies one typed tree/title/agent event. `nil` means the event changes
    /// no workspace row (for example a replayed add).
    /// What a run of events came to (`apply(_:agents:activity:)` with several).
    public struct Batch: Sendable {
        /// The rows the applied events changed, in the tree after the last of them.
        public var update: Update?
        /// How many of the events were applied: all of them, or the ones before `failure`'s.
        public var applied: Int
        /// Why the event at `applied` could not be applied (the caller lists the workspaces again).
        public var failure: (any Error)?
    }

    /// Applies `events` in order, in one call, and gives the rows they changed once. A busy Mac
    /// sends hundreds of events a second; one call an event copied the whole list of rows once an
    /// event (the caller still held the tree before it), 10,000 rows at a time. Here the tree is
    /// copied once for the run: the events after the first change it in place (`publish`). It
    /// stops at the first event that cannot be applied, with the ones before it applied.
    public func apply(_ events: [DaemonEvent], agents: AgentStates, activity: [Int: Date]) -> Batch {
        var ids = Set<String>()
        var topology = false
        var published = false
        var applied = 0
        var failure: (any Error)?
        for event in events {
            do {
                if let update = try apply(event, agents: agents, activity: activity) {
                    ids.formUnion(update.changedWorkspaceIDs)
                    topology = topology || update.topology
                    published = true
                }
                applied += 1
            } catch {
                failure = error
                break
            }
        }
        var update = published ? stamped(tree.map { Update(tree: $0, changedWorkspaceIDs: ids, topology: topology) }) : nil
        if let current = update?.tree {
            var rows = ChangedRows()
            rows.listed.reserveCapacity(ids.count)
            // (A closed workspace has no row.)
            for id in ids {
                guard let slot = slot(of: id, in: current) else { continue }
                if slot.home { rows.home.append(current.homeWorkspaces[slot.index]) } else { rows.listed.append(current.workspaces[slot.index]) }
            }
            update?.changedRows = rows
        }
        return Batch(update: update, applied: applied, failure: failure)
    }

    public func apply(_ event: DaemonEvent, agents: AgentStates, activity: [Int: Date]) throws -> Update? {
        guard tree != nil else { throw ProjectionError.needsSnapshot }
        let oldAgents = self.agents
        let oldActivity = self.activity
        self.agents = agents
        self.activity = activity
        do {
            switch event {
            case .delta(let delta):
                let changed = try apply(delta)
                return try publish(changed: changed.ids, topology: changed.topology)
            case .titleChanged(let surface, let title):
                guard let rowIndex = rowIndex(surface: surface) else {
                    // A tab of a row that has not come yet: its page's row takes the title.
                    if progressive != nil {
                        keptTitles[surface] = title
                        return nil
                    }
                    throw ProjectionError.needsSnapshot
                }
                let id = try rowID(at: rowIndex)
                var value = try rowValue(id)
                Self.setTitle(&value, surface: surface, title: title)
                raw.set(value, for: id)
                return try publish(changed: [id], topology: false)
            case .agentChanged(let surface, _, _, _, _):
                guard let rowIndex = rowIndex(surface: surface) else {
                    // The roster holds it: the row reads it when its page comes.
                    if progressive != nil { return nil }
                    throw ProjectionError.needsSnapshot
                }
                let id = try rowID(at: rowIndex)
                return try publish(changed: [id], topology: false)
            case .notification:
                // The event carries text, but unread markers live in the snapshot.
                throw ProjectionError.needsSnapshot
            case .other, .surfaceOutput, .macStarting:
                return nil
            case .treeChanged, .resubscribe:
                throw ProjectionError.needsSnapshot
            }
        } catch {
            self.agents = oldAgents
            self.activity = oldActivity
            throw error
        }
    }

    /// Updates all rows touched by an agent roster or pending-question change.
    /// This lets setPending and list-agents update only the affected rows.
    public func updateAgents(agents: AgentStates, activity: [Int: Date]) throws -> Update? {
        rosterWrites += 1
        let old = self.agents
        self.agents = agents
        self.activity = activity
        var surfaces = Set<Int>()
        for surface in Set(old.bySurface.keys).union(agents.bySurface.keys)
            where old.bySurface[surface] != agents.bySurface[surface] { surfaces.insert(surface) }
        if old.pending != agents.pending || old.waitingFor != agents.waitingFor || old.chatTitles != agents.chatTitles {
            var sessions = Set(old.pending.keys).union(agents.pending.keys).union(old.waitingFor.keys).union(agents.waitingFor.keys)
            for session in Set(old.chatTitles.keys).union(agents.chatTitles.keys)
                where old.chatTitles[session] != agents.chatTitles[session] { sessions.insert(session) }
            for session in sessions {
                if let listed = sessionSurfaces[session] { surfaces.formUnion(listed.keys) }
            }
        }
        guard !surfaces.isEmpty else { return nil }
        var IDs = Set<String>()
        for surface in surfaces {
            guard let index = rowIndex(surface: surface) else { continue }
            IDs.insert(try rowID(at: index))
        }
        guard !IDs.isEmpty else { return nil }
        return try publish(changed: IDs, topology: false)
    }

    // MARK: Delta patching

    private func apply(_ delta: DaemonTreeDelta) throws -> (ids: Set<String>, topology: Bool) {
        if let eventRegistry = delta.registryID, let registryID, eventRegistry != registryID {
            throw ProjectionError.needsSnapshot
        }
        var nextRevision: Int?
        if delta.kind.isWorkspace, let next = delta.workspaceRevision {
            if let current = revision {
                if next <= current { return ([], false) }
                if next != current + 1 { throw ProjectionError.needsSnapshot }
            }
            nextRevision = next
        }
        if let rule = progressive, let handle = delta.workspace {
            // The rule says whether the event applies now, waits for its row's page, or is dropped.
            let held = rowIndex(workspace: handle, key: delta.workspaceKey) != nil
            let event: ProgressiveRule.Event
            if delta.kind == .workspaceClosed {
                event = .closed
            } else if delta.kind.isWorkspace, delta.entity != nil {
                // An add or a move says where the row is, so it is held from here; a rename of a
                // row that has not come waits for its page.
                event = .whole(inRange: held || delta.kind == .workspaceAdded || delta.kind == .workspaceMoved)
            } else {
                event = .nested
            }
            let token = nextToken
            nextToken += 1
            let verdict = rule.event(handle, event, token: token)
            for freed in verdict.freed { keptDeltas.removeValue(forKey: freed) }
            if verdict.action != .apply {
                if verdict.action == .keep { keptDeltas[token] = delta }
                if verdict.action == .drop, delta.kind == .workspaceClosed, !held { ghosts += 1 }
                if let nextRevision { revision = nextRevision }
                return ([], false)
            }
        }
        if delta.kind.isWorkspace {
            let delta = progressive == nil ? delta : placed(delta, held: rowIndex(workspace: delta.workspace, key: delta.workspaceKey))
            let result = try patchWorkspace(delta)
            if let nextRevision { revision = nextRevision }
            return result
        }
        guard let workspaceIndex = rowIndex(workspace: delta.workspace, key: delta.workspaceKey) else {
            // A replayed close can arrive after its original close was applied.
            // There is no state to recover for it.
            if delta.kind.isClose { return ([], false) }
            throw ProjectionError.needsSnapshot
        }
        let entity = delta.entity.flatMap(Self.object)
        // Close events need no entity; all other events do.
        guard entity != nil || delta.kind.isClose else { throw ProjectionError.needsSnapshot }
        let id = try rowID(at: workspaceIndex)
        var value = try rowValue(id)
        let changed = try patchNested(delta, in: &value, entity: entity)
        raw.set(value, for: id)
        // A tab, pane or screen change can make the row a window's Home (its page tab arrives
        // after the workspace) or end one: the row's place in the list follows it.
        let isHome = DaemonTree.isHomeRow(value)
        if rows[workspaceIndex].isHome != isHome {
            rows[workspaceIndex].isHome = isHome
            rowsReordered = true
        }
        if changed { removedMetadata[id] = metadata[id] }
        refreshMetadata(for: id, at: workspaceIndex, from: value)
        guard entity != nil else { return changed ? (Set([id]), true) : ([], false) }
        if !changed && (delta.kind.isAdd || delta.kind.isClose) { return ([], false) }
        // Renames keep structure intact. Changed entities may replace children
        // or change tab kind, so retain the full consumer reconciliation there.
        return (Set([id]), delta.kind != .tabRenamed && delta.kind != .screenRenamed)
    }

    private func patchWorkspace(_ delta: DaemonTreeDelta) throws -> (ids: Set<String>, topology: Bool) {
        if delta.kind == .workspaceAdded {
            if rowIndex(workspace: delta.workspace, key: delta.workspaceKey) != nil {
                // A subscribe-before-snapshot replay may contain the add that
                // is already represented by the snapshot. It is a no-op.
                return ([], false)
            }
            guard let entity = delta.entity.flatMap(Self.object) else { throw ProjectionError.needsSnapshot }
            let row = Row(entity)
            // Two rows under one key would share one raw row: only a whole list sorts that out.
            guard rowIndex(key: row.key) == nil else { throw ProjectionError.needsSnapshot }
            let index = min(max(delta.index ?? rows.count, 0), rows.count)
            rows.insert(row, at: index)
            raw.set(entity, for: row.key)
            setMetadata(Self.metadata(for: entity), for: row.key)
            // Insertion shifts every later row's index.
            rebuildRowIndexes()
            return (Set([row.key]), true)
        }
        guard let index = rowIndex(workspace: delta.workspace, key: delta.workspaceKey) else {
            if delta.kind.isClose { return ([], false) }
            // A workspace that moved while the list was read in pages can be in none of them: it
            // left the pages still to come for a place among the ones read. Its move carries the
            // whole row, so it goes in where the Mac put it; reading the whole list again for it
            // took as long as the list is.
            if delta.kind == .workspaceMoved, let entity = delta.entity.flatMap(Self.object) {
                let row = Row(entity)
                guard rowIndex(key: row.key) == nil else { throw ProjectionError.needsSnapshot }
                rows.insert(row, at: min(max(delta.index ?? rows.count, 0), rows.count))
                raw.set(entity, for: row.key)
                setMetadata(Self.metadata(for: entity), for: row.key)
                rebuildRowIndexes()
                return (Set([row.key]), true)
            }
            throw ProjectionError.needsSnapshot
        }
        let oldID = try rowID(at: index)
        if delta.kind == .workspaceClosed {
            removedMetadata[oldID] = setMetadata(nil, for: oldID)
            rows.remove(at: index)
            raw.remove(oldID)
            rebuildRowIndexes()
            return (Set([oldID]), true)
        }
        guard let entity = delta.entity.flatMap(Self.object) else { throw ProjectionError.needsSnapshot }
        let row = Row(entity)
        if row.key != oldID, rowIndex(key: row.key) != nil { throw ProjectionError.needsSnapshot }
        let oldHandle = rows[index].handle
        rows[index] = row
        if row.key != oldID { raw.remove(oldID) }
        raw.set(entity, for: row.key)
        removedMetadata[oldID] = metadata[oldID]
        if row.key != oldID { setMetadata(nil, for: oldID) }
        refreshMetadata(for: row.key, at: index, from: entity)
        if delta.kind == .workspaceMoved, let target = delta.index {
            let moved = rows.remove(at: index)
            rows.insert(moved, at: min(max(target, 0), rows.count))
            rebuildRowIndexes()
        } else if row.key != oldID || row.handle != oldHandle {
            rebuildRowIndexes()
        }
        return (Set([oldID, row.key]), true)
    }

    /// Patches a screen, pane, or tab in-place. Returns whether row topology
    /// changed (add/close); metadata/rename deltas preserve the row identity.
    private func patchNested(_ delta: DaemonTreeDelta, in workspace: inout [String: Any], entity: [String: Any]?) throws -> Bool {
        guard var screens = workspace["screens"] as? [[String: Any] ] else { throw ProjectionError.needsSnapshot }
        guard let screenID = delta.screen else { throw ProjectionError.needsSnapshot }
        if delta.kind.rawValue.hasPrefix("screen-") {
            if delta.kind.isAdd {
                guard let entity else { throw ProjectionError.needsSnapshot }
                if screens.contains(where: { ($0["id"] as? Int) == screenID }) { return false }
                screens.insert(entity, at: min(max(delta.index ?? screens.count, 0), screens.count))
                workspace["screens"] = screens
                return true
            }
            guard let screenIndex = screens.firstIndex(where: { ($0["id"] as? Int) == screenID }) else {
                if delta.kind.isClose { return false }
                throw ProjectionError.needsSnapshot
            }
            if delta.kind.isClose { screens.remove(at: screenIndex) }
            else {
                guard let entity else { throw ProjectionError.needsSnapshot }
                screens[screenIndex] = entity
            }
            workspace["screens"] = screens
            return true
        }
        guard let screenIndex = screens.firstIndex(where: { ($0["id"] as? Int) == screenID }) else {
            if delta.kind.isClose { return false }
            throw ProjectionError.needsSnapshot
        }
        guard var panes = screens[screenIndex]["panes"] as? [[String: Any]], let paneID = delta.pane else { throw ProjectionError.needsSnapshot }
        if delta.kind.rawValue.hasPrefix("pane-") {
            if delta.kind.isAdd {
                guard let entity else { throw ProjectionError.needsSnapshot }
                if panes.contains(where: { ($0["id"] as? Int) == paneID }) { return false }
                panes.insert(entity, at: min(max(delta.index ?? panes.count, 0), panes.count))
                screens[screenIndex]["panes"] = panes
                workspace["screens"] = screens
                return true
            }
            guard let paneIndex = panes.firstIndex(where: { ($0["id"] as? Int) == paneID }) else {
                if delta.kind.isClose { return false }
                throw ProjectionError.needsSnapshot
            }
            if delta.kind.isClose { panes.remove(at: paneIndex) }
            else {
                guard let entity else { throw ProjectionError.needsSnapshot }
                panes[paneIndex] = entity
            }
            screens[screenIndex]["panes"] = panes
            workspace["screens"] = screens
            return true
        }
        guard let paneIndex = panes.firstIndex(where: { ($0["id"] as? Int) == paneID }),
              var tabs = panes[paneIndex]["tabs"] as? [[String: Any]], let surface = delta.surface else {
            if delta.kind.isClose { return false }
            throw ProjectionError.needsSnapshot
        }
        let selectedIndex = panes[paneIndex]["active_tab"] as? Int
        let selected = selectedIndex.flatMap {
            tabs.indices.contains($0) ? tabs[$0]["surface"] as? Int : nil
        }
        if delta.kind.isAdd {
            guard let entity else { throw ProjectionError.needsSnapshot }
            if tabs.contains(where: { ($0["surface"] as? Int) == surface }) { return false }
            tabs.insert(entity, at: min(max(delta.index ?? tabs.count, 0), tabs.count))
        } else {
            guard let tabIndex = tabs.firstIndex(where: { ($0["surface"] as? Int) == surface }) else {
                if delta.kind.isClose { return false }
                throw ProjectionError.needsSnapshot
            }
            if delta.kind.isClose { tabs.remove(at: tabIndex) }
            else {
                guard let entity else { throw ProjectionError.needsSnapshot }
                tabs[tabIndex] = entity
                if let destination = delta.index, destination != tabIndex {
                    let moved = tabs.remove(at: tabIndex)
                    tabs.insert(moved, at: min(max(destination, 0), tabs.count))
                }
            }
        }
        // Selection is a surface identity; active_tab is only its current
        // position. Preserve it through every membership/order mutation.
        if let selected, let index = tabs.firstIndex(where: { $0["surface"] as? Int == selected }) {
            panes[paneIndex]["active_tab"] = index
        } else if delta.kind.isClose, selected == surface, let selectedIndex {
            // Match the daemon's close policy: preceding tab, or the first
            // survivor when closing index zero. Empty panes have no selection.
            if tabs.isEmpty { panes[paneIndex].removeValue(forKey: "active_tab") }
            else { panes[paneIndex]["active_tab"] = min(max(selectedIndex - 1, 0), tabs.count - 1) }
        }
        panes[paneIndex]["tabs"] = tabs
        screens[screenIndex]["panes"] = panes
        workspace["screens"] = screens
        return delta.kind.isAdd || delta.kind.isClose
    }

    // MARK: Projection and row parsing

    /// Publishes the rows in `IDs`. A one-row change costs one row at any
    /// workspace count: rows and tree slots come from the indexes, the row is
    /// replaced in place, and the derived maps change only where the row's
    /// entries differ (so their storage, shared with the last published tree,
    /// is not copied). The whole list is read again only when its order,
    /// membership or arrangement inputs changed.
    private func publish(changed IDs: Set<String>, topology: Bool) throws -> Update? {
        guard var current = tree, !IDs.isEmpty else { return nil }
        // The stored tree lets go of its rows while they change: with no one else holding them
        // (a run of events, after its first), a row is written in place instead of into a copy
        // of the whole list. It takes them back however this ends.
        tree = nil
        defer { tree = current }
        var changed = Set<String>()
        // The tree's membership or order changed, so its slots are stale.
        var reshaped = false
        // A replaced row's pin or arrangement inputs changed.
        var rearranged = false
        for id in IDs {
            guard let index = rowIndex(key: id) else {
                // A closed row is removed from the current tree below.
                continue
            }
            let slot = slot(of: id, in: current)
            let old = slot.map { Self.workspace(at: $0, in: current) }
            let value = try rowValue(id)
            let parsed = try parseRow(value, previous: old)
            switch replace(parsed, id: id, old: old, slot: slot, in: &current) {
            case .inPlace(let sameArrangement): if !sameArrangement { rearranged = true }
            case .moved:
                reshaped = true
                rebuildTreeSlots(current)
            }
            refreshMetadata(for: id, at: index, from: value)
            changed.insert(id)
        }
        // Closed workspaces no longer have a raw row; remove them from the
        // value tree and all index maps. Only a changed id can have closed:
        // every other tree workspace still has its row.
        for id in IDs where rowIndex(key: id) == nil {
            guard let slot = slot(of: id, in: current) else { continue }
            remove(Self.workspace(at: slot, in: current), from: &current)
            changed.insert(id)
            reshaped = true
            rebuildTreeSlots(current)
        }
        if topology, reshaped || rearranged || rowsReordered {
            let before = current.workspaces
            reorder(&current)
            if keepsPreviousPlaces { current.apply(arrangement, keeping: before) } else { current.apply(arrangement) }
            scannedRows += current.workspaces.count
            rowsReordered = false
            rebuildTreeSlots(current)
        }
        current.revision = revision
        current.registryID = registryID
        return Update(tree: current, changedWorkspaceIDs: changed, topology: topology)
    }

    /// Forgets the held revisions, so the Mac's next list is a whole one and not `unchanged`
    /// (`WorkspaceSync.listWhole`).
    func forgetKnown() {
        known = nil
    }

    /// The Mac's row `key`. A row the disk cannot give back is asked of the Mac again: the held
    /// revisions are forgotten, so its next list is a whole one and not `unchanged`.
    private func rowValue(_ key: String) throws -> [String: Any] {
        do {
            return try raw.value(key)
        } catch {
            known = nil
            throw ProjectionError.needsSnapshot
        }
    }

    private func parseRow(_ value: [String: Any], previous: Workspace?) throws -> DaemonTree {
        var data: [String: Any] = ["workspaces": [value]]
        if let revision { data["workspace_revision"] = revision }
        if let registryID { data["registry_id"] = registryID }
        let envelope: [String: Any] = ["ok": true, "data": data]
        let bytes = try JSONSerialization.data(withJSONObject: envelope)
        return try DaemonTree(reply: bytes, macID: macID, previous: previous.map { [$0] } ?? [], agents: agents, activity: activity)
    }

    private enum Replacement {
        /// Replaced at its own place; `sameArrangement` when its resource id
        /// and legacy pin are what they were, so pins and places still hold.
        case inPlace(sameArrangement: Bool)
        /// Added, removed, or moved between the home and listed workspaces.
        case moved
    }

    private func replace(_ parsed: DaemonTree, id: String, old: Workspace?, slot: TreeSlot?,
                         in current: inout DaemonTree) -> Replacement {
        guard var replacement = parsed.workspaces.first ?? parsed.homeWorkspaces.first else {
            if let old { remove(old, from: &current) }
            return .moved
        }
        guard let old, let slot, replacement.isHome == slot.home else {
            // New, or between home and the list: remove and insert, as a
            // whole-list change.
            let oldHomeIndex = old.flatMap { old in current.homeWorkspaces.firstIndex { $0.id == old.id } }
            let oldIndex = old.flatMap { old in current.workspaces.firstIndex { $0.id == old.id } }
            scannedRows += current.workspaces.count + current.homeWorkspaces.count
            if let old {
                remove(old, from: &current)
                Self.keepArrangement(of: old, in: &replacement)
            }
            if replacement.isHome {
                current.homeWorkspaces.insert(replacement, at: min(oldHomeIndex ?? current.homeWorkspaces.count, current.homeWorkspaces.count))
            } else {
                current.workspaces.insert(replacement, at: min(oldIndex ?? current.workspaces.count, current.workspaces.count))
            }
            Self.merge(parsed, into: &current)
            return .moved
        }
        Self.keepArrangement(of: old, in: &replacement)
        if slot.home {
            if current.homeWorkspaces[slot.index] != replacement { current.homeWorkspaces[slot.index] = replacement }
        } else if current.workspaces[slot.index] != replacement {
            current.workspaces[slot.index] = replacement
        }
        // The same entries `remove` then `merge` leave, written only where
        // they differ.
        let rowMetadata = removedMetadata.removeValue(forKey: id) ?? metadata[id]
        let tabs = rowMetadata?.tabs ?? Set(old.tabStubs.map(\.id))
        let tabSurfaces = rowMetadata?.surfaces ?? Set(old.tabStubs.compactMap { current.surfaces[$0.id] })
        Self.replaceEntries(&current.agentTabs, keys: tabs, with: parsed.agentTabs)
        Self.replaceEntries(&current.surfaces, keys: tabs, with: parsed.surfaces)
        Self.replaceEntries(&current.directories, keys: tabs, with: parsed.directories)
        Self.replaceEntries(&current.tabPlaces, keys: tabs, with: parsed.tabPlaces)
        Self.replaceEntries(&current.terminals, keys: tabs, with: parsed.terminals)
        Self.replaceEntries(&current.notificationMarkers, keys: tabSurfaces, with: parsed.notificationMarkers)
        Self.replaceEntries(&current.groupPanes, keys: rowMetadata?.groups ?? [], with: parsed.groupPanes)
        Self.replaceEntries(&current.panes, keys: [id], with: parsed.panes)
        Self.replaceEntries(&current.workspaceNumbers, keys: [id], with: parsed.workspaceNumbers)
        let wasPinned = current.legacyPinned.contains(id)
        if wasPinned, !parsed.legacyPinned.contains(id) { current.legacyPinned.remove(id) }
        for pinned in parsed.legacyPinned where !current.legacyPinned.contains(pinned) { current.legacyPinned.insert(pinned) }
        return .inPlace(sameArrangement: old.resourceID == replacement.resourceID && wasPinned == current.legacyPinned.contains(id))
    }

    private static func keepArrangement(of old: Workspace, in replacement: inout Workspace) {
        replacement.isPinned = old.isPinned
        replacement.pinIndex = old.pinIndex
        replacement.pinItemID = old.pinItemID
        replacement.sidebarIndex = old.sidebarIndex
        replacement.group = old.group
    }

    private static func merge(_ parsed: DaemonTree, into current: inout DaemonTree) {
        current.agentTabs.merge(parsed.agentTabs) { _, new in new }
        current.surfaces.merge(parsed.surfaces) { _, new in new }
        current.directories.merge(parsed.directories) { _, new in new }
        current.panes.merge(parsed.panes) { _, new in new }
        current.tabPlaces.merge(parsed.tabPlaces) { _, new in new }
        current.terminals.merge(parsed.terminals) { _, new in new }
        current.workspaceNumbers.merge(parsed.workspaceNumbers) { _, new in new }
        current.groupPanes.merge(parsed.groupPanes) { _, new in new }
        current.notificationMarkers.merge(parsed.notificationMarkers) { _, new in new }
        current.legacyPinned.formUnion(parsed.legacyPinned)
    }

    /// `dict` without `keys`, then with `new`: what removing a row's entries
    /// and merging its new ones gives, writing only the entries that change.
    private static func replaceEntries<Key: Hashable, Value: Equatable>(_ dict: inout [Key: Value], keys: Set<Key>, with new: [Key: Value]) {
        for key in keys where new[key] == nil && dict[key] != nil { dict.removeValue(forKey: key) }
        for (key, value) in new where dict[key] != value { dict[key] = value }
    }

    private func remove(_ workspace: Workspace, from tree: inout DaemonTree) {
        scannedRows += tree.workspaces.count + tree.homeWorkspaces.count
        tree.workspaces.removeAll { $0.id == workspace.id }
        tree.homeWorkspaces.removeAll { $0.id == workspace.id }
        // A changed row has already refreshed `metadata`; consume the
        // previous membership captured by apply so removed tabs and groups
        // are purged from the derived dictionaries.
        let rowMetadata = removedMetadata.removeValue(forKey: workspace.id) ?? metadata[workspace.id]
        let tabs = rowMetadata?.tabs ?? Set(workspace.tabStubs.map(\.id))
        let tabSurfaces = rowMetadata?.surfaces ?? Set(workspace.tabStubs.compactMap { tree.surfaces[$0.id] })
        for tab in tabs {
            tree.agentTabs.removeValue(forKey: tab)
            tree.surfaces.removeValue(forKey: tab)
            tree.directories.removeValue(forKey: tab)
            tree.tabPlaces.removeValue(forKey: tab)
            if let terminal = tree.terminals.removeValue(forKey: tab) { _ = terminal }
        }
        for surface in tabSurfaces { tree.notificationMarkers.removeValue(forKey: surface) }
        for group in rowMetadata?.groups ?? [] { tree.groupPanes.removeValue(forKey: group) }
        tree.panes.removeValue(forKey: workspace.id)
        tree.workspaceNumbers.removeValue(forKey: workspace.id)
        tree.legacyPinned.remove(workspace.id)
    }

    private func reorder(_ tree: inout DaemonTree) {
        scannedRows += rows.count + tree.workspaces.count + tree.homeWorkspaces.count
        let byID = Dictionary((tree.workspaces + tree.homeWorkspaces).map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        tree.workspaces = rows.filter { !$0.isHome }.compactMap { byID[$0.key] }
        tree.homeWorkspaces = rows.filter(\.isHome).compactMap { byID[$0.key] }
    }

    // MARK: Raw lookup helpers

    /// The first row with `key` or `workspace` as its handle, as a scan of
    /// the rows finds it.
    private func rowIndex(workspace: Int?, key: String?) -> Int? {
        let byKey = key.flatMap { keyRows[$0] }
        let byHandle = workspace.flatMap { handleRows[$0] }
        // The indexes are rebuilt with every insert, remove, move and re-key;
        // one that disagrees with the rows falls back to reading them.
        let stale = byKey.map { !rows.indices.contains($0) || rows[$0].key != key } == true
            || byHandle.map { !rows.indices.contains($0) || rows[$0].handle != workspace } == true
        if stale {
            scannedRows += rows.count
            return rows.firstIndex { row in
                (key != nil && row.key == key) || (workspace != nil && row.handle == workspace)
            }
        }
        if let byKey, let byHandle { return min(byKey, byHandle) }
        return byKey ?? byHandle
    }

    private func rowIndex(key: String) -> Int? {
        rowIndex(workspace: nil, key: key)
    }

    private func rowIndex(surface: Int) -> Int? {
        surfaceRows[surface]
    }

    private func rowID(at index: Int) throws -> String {
        guard rows.indices.contains(index) else { throw ProjectionError.needsSnapshot }
        return rows[index].key
    }

    private static func rowKey(_ row: [String: Any]) -> String {
        (row["key"] as? String) ?? (row["id"] as? Int).map { "w\($0)" } ?? ""
    }

    private static func object(_ data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func tabs(_ row: [String: Any]) -> [[String: Any]] {
        (row["screens"] as? [[String: Any]] ?? []).flatMap { screen in
            (screen["panes"] as? [[String: Any]] ?? []).flatMap { $0["tabs"] as? [[String: Any]] ?? [] }
        }
    }

    private static func metadata(for row: [String: Any]) -> RowMetadata {
        var tabs = Set<String>(), surfaces = Set<Int>(), groups = Set<String>(), sessions: [Int: String] = [:]
        for tab in Self.tabs(row) {
            guard let surface = tab["surface"] as? Int else { continue }
            surfaces.insert(surface)
            tabs.insert(DaemonTree.tabID(surface: surface))
            if let session = Self.agentSession(tab) { sessions[surface] = session }
        }
        for screen in row["screens"] as? [[String: Any]] ?? [] {
            for pane in screen["panes"] as? [[String: Any]] ?? [] {
                for group in pane["tab_groups"] as? [[String: Any]] ?? [] {
                    if let id = group["id"] as? String { groups.insert(id) }
                }
            }
        }
        return RowMetadata(tabs: tabs, surfaces: surfaces, groups: groups, sessions: sessions)
    }

    /// Rebuilds the key, handle and surface indexes after rows were inserted,
    /// removed, moved or re-keyed, from the cached row metadata.
    private func rebuildRowIndexes() {
        scannedRows += rows.count
        keyRows = [:]
        handleRows = [:]
        surfaceRows = [:]
        for (index, row) in rows.enumerated() {
            if keyRows[row.key] == nil { keyRows[row.key] = index }
            if let handle = row.handle, handleRows[handle] == nil { handleRows[handle] = index }
            for surface in metadata[row.key]?.surfaces ?? [] { surfaceRows[surface] = index }
        }
        rowsReordered = true
    }

    private func rebuildTreeSlots(_ tree: DaemonTree) {
        scannedRows += tree.workspaces.count + tree.homeWorkspaces.count
        treeSlots = [:]
        for (index, workspace) in tree.workspaces.enumerated() where treeSlots[workspace.id] == nil {
            treeSlots[workspace.id] = TreeSlot(home: false, index: index)
        }
        for (index, workspace) in tree.homeWorkspaces.enumerated() where treeSlots[workspace.id] == nil {
            treeSlots[workspace.id] = TreeSlot(home: true, index: index)
        }
    }

    /// The workspace's place in `tree`: the listed workspaces first, then
    /// home, as a scan of both finds it.
    private func slot(of id: String, in tree: DaemonTree) -> TreeSlot? {
        if let slot = treeSlots[id] {
            let count = slot.home ? tree.homeWorkspaces.count : tree.workspaces.count
            if slot.index < count, Self.workspace(at: slot, in: tree).id == id { return slot }
        }
        // Not indexed (a new row) or stale: read the lists.
        scannedRows += tree.workspaces.count + tree.homeWorkspaces.count
        if let index = tree.workspaces.firstIndex(where: { $0.id == id }) { return TreeSlot(home: false, index: index) }
        return tree.homeWorkspaces.firstIndex { $0.id == id }.map { TreeSlot(home: true, index: $0) }
    }

    private static func workspace(at slot: TreeSlot, in tree: DaemonTree) -> Workspace {
        slot.home ? tree.homeWorkspaces[slot.index] : tree.workspaces[slot.index]
    }

    private func refreshMetadata(for id: String, at index: Int, from value: [String: Any]) {
        let old = setMetadata(Self.metadata(for: value), for: id)
        let next = metadata[id]
        for surface in old?.surfaces ?? [] where next?.surfaces.contains(surface) == false {
            surfaceRows.removeValue(forKey: surface)
        }
        for surface in next?.surfaces ?? [] { surfaceRows[surface] = index }
    }

    /// Sets (or with nil removes) a row's metadata and keeps the session
    /// index in step. Returns the metadata it replaced.
    @discardableResult
    private func setMetadata(_ next: RowMetadata?, for id: String) -> RowMetadata? {
        let old: RowMetadata?
        if let next { old = metadata.updateValue(next, forKey: id) } else { old = metadata.removeValue(forKey: id) }
        for (surface, session) in old?.sessions ?? [:] where next?.sessions[surface] != session {
            let count = (sessionSurfaces[session]?[surface] ?? 1) - 1
            sessionSurfaces[session]?[surface] = count > 0 ? count : nil
            if sessionSurfaces[session]?.isEmpty == true { sessionSurfaces.removeValue(forKey: session) }
        }
        for (surface, session) in next?.sessions ?? [:] where old?.sessions[surface] != session {
            sessionSurfaces[session, default: [:]][surface, default: 0] += 1
        }
        return old
    }

    private static func agentSession(_ tab: [String: Any]) -> String? {
        ((tab["conversation"] as? [String: Any])?["agent_session"] as? [String: Any])?["session"] as? String
    }
}

fileprivate extension WorkspaceProjection {
    static func setTitle(_ value: inout [String: Any], surface: Int, title: String) {
        guard var screens = value["screens"] as? [[String: Any]] else { return }
        for screenIndex in screens.indices {
            guard var panes = screens[screenIndex]["panes"] as? [[String: Any]] else { continue }
            for paneIndex in panes.indices {
                guard var tabs = panes[paneIndex]["tabs"] as? [[String: Any]] else { continue }
                guard let tabIndex = tabs.firstIndex(where: { ($0["surface"] as? Int) == surface }) else { continue }
                tabs[tabIndex]["title"] = title
                panes[paneIndex]["tabs"] = tabs
                screens[screenIndex]["panes"] = panes
                value["screens"] = screens
                return
            }
        }
    }
}

extension WorkspaceProjection {
    /// The fields of a whole `list-workspaces` reply that a client sends back
    /// as `known` (`list-workspaces-known-v1`, cmux-tui
    /// `server/list_workspaces_page.rs`). The daemon compares them; the phone
    /// only echoes what it was given.
    public struct KnownTree: Sendable, Equatable {
        var registryID: String?
        var generation: String?
        var workspaceRevision: Int?
        var paneRevision: Int?
        var terminalRevision: Int?
        var treeRevision: String

        /// From a reply's `data`; nil when it has no `tree_revision` (an older
        /// daemon, a list sent without `known`, or a `limit` page).
        init?(_ data: [String: Any]) {
            guard let treeRevision = data["tree_revision"] as? String else { return nil }
            self.treeRevision = treeRevision
            registryID = data["registry_id"] as? String
            generation = data["generation"] as? String
            workspaceRevision = data["workspace_revision"] as? Int
            paneRevision = data["pane_revision"] as? Int
            terminalRevision = data["terminal_revision"] as? Int
        }

        /// The `known` object of a `list-workspaces` request.
        public var params: [String: Any] {
            var params: [String: Any] = ["tree_revision": treeRevision]
            if let registryID { params["registry_id"] = registryID }
            if let generation { params["generation"] = generation }
            if let workspaceRevision { params["workspace_revision"] = workspaceRevision }
            if let paneRevision { params["pane_revision"] = paneRevision }
            if let terminalRevision { params["terminal_revision"] = terminalRevision }
            return params
        }
    }
}
