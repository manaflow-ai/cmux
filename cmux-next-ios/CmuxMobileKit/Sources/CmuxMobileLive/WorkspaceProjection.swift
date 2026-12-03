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

        public init(tree: DaemonTree, changedWorkspaceIDs: Set<String>, topology: Bool = false) {
            self.tree = tree
            self.changedWorkspaceIDs = changedWorkspaceIDs
            self.topology = topology
        }
    }

    public enum ProjectionError: Error, Equatable, Sendable {
        /// The event cannot be safely applied (missing entity, unknown handle,
        /// or a revision gap); caller must issue a full list-workspaces.
        case needsSnapshot
        case malformedSnapshot
    }

    fileprivate struct Row {
        var value: [String: Any]
        var key: String
        var handle: Int?

        var isHome: Bool { value["kind"] as? String == "home" }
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

    private enum Placement {
        /// A listed row added or moved to `position` in `order`.
        case row(String, position: Int)
        case closed(String)
    }

    /// Where a placed row goes among the listed workspaces: first, or after the tree index of
    /// the nearest listed row before it in `order`.
    private enum Anchor {
        case first
        case after(Int)

        /// The index the row takes, the row itself first taken out of `from` (a move).
        func target(movingFrom from: Int? = nil) -> Int {
            switch self {
            case .first: return 0
            case .after(let index): return (from.map { index > $0 } == true ? index - 1 : index) + 1
            }
        }
    }

    /// Each row under an ID it keeps while it lives (`rowID`), and the rows' order as a list of
    /// those IDs. The key, handle and surface indexes name row IDs, not positions, so a workspace
    /// added, closed or moved changes its own entries and one ID in `order`; it does not rebuild
    /// every row's entries (RFD 0227 fix 5).
    private var rows: [Int: Row] = [:]
    private var order: [Int] = []
    private var nextRowID = 0
    /// No two rows share a key, a handle or a surface, so every index entry is the only row with
    /// it and a removed row's entries can simply go. A collision (a re-key, a surface listed by
    /// two rows) makes every topology change rebuild the indexes, as before, until the next
    /// rebuild finds none.
    private var indexesUnique = true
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
    /// Row IDs by key and by daemon handle (the first row in order with it), so a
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
    /// What the last add, close or move did to a tree that was in `order`'s order: `publish`
    /// puts that one workspace in place and fixes the slots it shifted, without `reorder` or a
    /// slot rebuild (RFD 0227 fix 5c). Nil for every other change.
    private var placement: Placement?
    /// Off, every add, close and move reorders the tree and rebuilds its slots, as before fix 5c:
    /// the cost test's before number, measured in the same harness.
    private var placesIncrementally = true
    /// Rows a topology change read or wrote to put the tree in order: `reorder`'s pass, slot
    /// rebuilds and fix-ups, and scans of the tree for a row's place (RFD 0227 fix 5c).
    private(set) var placedRows = 0
    /// Rows read by whole-list passes (list scans, index rebuilds, reorders,
    /// the arrangement) since this projection was made: the work a delta adds
    /// beyond its own row. `WorkspaceProjectionCostTests` holds a one-row
    /// delta's share of it the same at 1,000 workspaces as at 200.
    private(set) var scannedRows = 0
    /// Rows written into the key, handle and surface indexes by whole rebuilds. A workspace
    /// added, closed or moved adds none (RFD 0227 fix 5).
    private(set) var reindexedRows = 0
    /// What this projection holds of the daemon's tree, sent back as `known`
    /// (`list-workspaces-known-v1`): the identity and revisions of the last
    /// whole list that carried a `tree_revision`. Nil until one did.
    public private(set) var known: KnownTree?
    /// Rosters written (`updateAgents`; tests: which line wrote to this projection).
    private(set) var rosterWrites = 0

    public init() {}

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
        let nextRows = values.compactMap { value -> Row? in
            guard let row = value as? [String: Any] else { return nil }
            return Row(value: row, key: Self.rowKey(row), handle: row["id"] as? Int)
        }
        guard nextRows.count == values.count,
              nextRows.allSatisfy({ !$0.key.isEmpty }),
              Set(nextRows.map(\.key)).count == nextRows.count else { throw ProjectionError.malformedSnapshot }
        var parsed = try DaemonTree(reply: snapshot, macID: macID, previous: previous, agents: agents, activity: activity)
        parsed.apply(arrangement)
        rows = [:]
        order = []
        for row in nextRows { order.append(insertRow(row)) }
        metadata = [:]
        sessionSurfaces = [:]
        for row in nextRows { setMetadata(Self.metadata(for: row.value), for: row.key) }
        removedMetadata = [:]
        rebuildRowIndexes()
        rowsReordered = false
        placement = nil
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

    /// The held tree in `arrangement`, after a list the daemon answered
    /// `unchanged` (the tree is current; only the order or pins were read
    /// again). Nil when the tree already has that arrangement.
    public func rearrange(_ arrangement: SidebarArrangement?) -> DaemonTree? {
        guard var current = tree, arrangement != self.arrangement else { return nil }
        self.arrangement = arrangement
        reorder(&current)
        current.apply(arrangement)
        rowsReordered = false
        placement = nil
        rebuildTreeSlots(current)
        tree = current
        return current
    }

    /// Applies one typed tree/title/agent event. `nil` means the event changes
    /// no workspace row (for example a replayed add).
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
                guard let rowIndex = rowIndex(surface: surface) else { throw ProjectionError.needsSnapshot }
                rows[rowIndex]!.setTitle(surface: surface, title: title)
                let id = try rowID(at: rowIndex)
                return try publish(changed: [id], topology: false)
            case .agentChanged(let surface, _, _, _, _):
                guard let rowIndex = rowIndex(surface: surface) else { throw ProjectionError.needsSnapshot }
                let id = try rowID(at: rowIndex)
                return try publish(changed: [id], topology: false)
            case .notification:
                // The event carries text, but unread markers live in the snapshot.
                throw ProjectionError.needsSnapshot
            case .other, .surfaceOutput:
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
        placement = nil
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
        if delta.kind.isWorkspace {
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
        guard let entity = delta.entity.flatMap(Self.object) else {
            // Close events need no entity; all other events do.
            guard delta.kind.isClose else { throw ProjectionError.needsSnapshot }
            let id = try rowID(at: workspaceIndex)
            let changed = try patchNested(delta, in: &rows[workspaceIndex]!.value, entity: nil)
            if changed { removedMetadata[id] = metadata[id] }
            refreshMetadata(for: id, at: workspaceIndex)
            if !changed { return ([], false) }
            return (Set([id]), changed)
        }
        let id = try rowID(at: workspaceIndex)
        let changed = try patchNested(delta, in: &rows[workspaceIndex]!.value, entity: entity)
        if changed { removedMetadata[id] = metadata[id] }
        refreshMetadata(for: id, at: workspaceIndex)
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
            let row = Row(value: entity, key: Self.rowKey(entity), handle: entity["id"] as? Int)
            let index = min(max(delta.index ?? order.count, 0), order.count)
            let added = insertRow(row)
            order.insert(added, at: index)
            if !rowsReordered { placement = .row(row.key, position: index) }
            setMetadata(Self.metadata(for: row.value), for: row.key)
            indexAdded(added)
            return (Set([row.key]), true)
        }
        guard let index = rowIndex(workspace: delta.workspace, key: delta.workspaceKey) else {
            if delta.kind.isClose { return ([], false) }
            throw ProjectionError.needsSnapshot
        }
        let oldID = try rowID(at: index)
        if delta.kind == .workspaceClosed {
            let surfaces = metadata[oldID]?.surfaces ?? []
            let inOrder = !rowsReordered
            removedMetadata[oldID] = setMetadata(nil, for: oldID)
            removeRow(index, surfaces: surfaces)
            if inOrder { placement = .closed(oldID) }
            return (Set([oldID]), true)
        }
        guard let entity = delta.entity.flatMap(Self.object) else { throw ProjectionError.needsSnapshot }
        let row = Row(value: entity, key: Self.rowKey(entity), handle: entity["id"] as? Int)
        let oldHandle = rows[index]!.handle
        rows[index] = row
        removedMetadata[oldID] = metadata[oldID]
        if row.key != oldID { setMetadata(nil, for: oldID) }
        refreshMetadata(for: row.key, at: index)
        if row.key != oldID || row.handle != oldHandle {
            if delta.kind == .workspaceMoved, let target = delta.index { moveRow(index, to: target) }
            rebuildRowIndexes()
        } else if delta.kind == .workspaceMoved, let target = delta.index {
            let inOrder = !rowsReordered
            if let position = moveRow(index, to: target), inOrder { placement = .row(row.key, position: position) }
            // The first row with a shared key or handle can change with the order.
            if !indexesUnique { rebuildRowIndexes() }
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
        let placement = placesIncrementally ? self.placement : nil
        self.placement = nil
        guard var current = tree, !IDs.isEmpty else { return nil }
        var changed = Set<String>()
        // The tree's membership or order changed, so its slots are stale.
        var reshaped = false
        // A replaced row's pin or arrangement inputs changed.
        var rearranged = false
        // The add, move or close put its workspace where `order` has it and fixed the slots.
        var placed = false
        for id in IDs {
            guard let index = rowIndex(key: id) else {
                // A closed row is removed from the current tree below.
                continue
            }
            var anchor: Anchor?
            if case .row(id, position: let position)? = placement { anchor = self.anchor(before: position, in: current) }
            // The slots name every workspace in the tree, so an added row without one is new.
            let slot = anchor != nil && treeSlots[id] == nil ? nil : slot(of: id, in: current)
            let old = slot.map { Self.workspace(at: $0, in: current) }
            let parsed = try parseRow(rows[index]!, previous: old)
            switch replace(parsed, id: id, old: old, slot: slot, anchor: anchor, in: &current) {
            case .inPlace(let sameArrangement): if !sameArrangement { rearranged = true }
            case .placed: placed = true
            case .moved:
                reshaped = true
                rebuildTreeSlots(current)
            }
            refreshMetadata(for: id, at: index)
            changed.insert(id)
        }
        // Closed workspaces no longer have a raw row; remove them from the
        // value tree and all index maps. Only a changed id can have closed:
        // every other tree workspace still has its row.
        for id in IDs where rowIndex(key: id) == nil {
            guard let slot = slot(of: id, in: current) else { continue }
            changed.insert(id)
            if case .closed(id)? = placement, !slot.home {
                remove(Self.workspace(at: slot, in: current), from: &current, listedAt: slot.index)
                treeSlots.removeValue(forKey: id)
                fixSlots(current, from: slot.index, through: current.workspaces.count - 1)
                placed = true
                continue
            }
            remove(Self.workspace(at: slot, in: current), from: &current)
            reshaped = true
            rebuildTreeSlots(current)
        }
        if topology, reshaped || rearranged || rowsReordered {
            // Placed alone, the tree already has `order`'s order and every slot.
            let inOrder = placed && !reshaped
            if !inOrder { reorder(&current) }
            current.apply(arrangement)
            scannedRows += current.workspaces.count
            rowsReordered = false
            if !inOrder { rebuildTreeSlots(current) }
        }
        current.revision = revision
        current.registryID = registryID
        tree = current
        return Update(tree: current, changedWorkspaceIDs: changed, topology: topology)
    }

    private func parseRow(_ row: Row, previous: Workspace?) throws -> DaemonTree {
        var data: [String: Any] = ["workspaces": [row.value]]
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
        /// Added or moved to its anchor, its slot and the slots it shifted fixed.
        case placed
    }

    private func replace(_ parsed: DaemonTree, id: String, old: Workspace?, slot: TreeSlot?, anchor: Anchor?,
                         in current: inout DaemonTree) -> Replacement {
        guard var replacement = parsed.workspaces.first ?? parsed.homeWorkspaces.first else {
            if let old { remove(old, from: &current) }
            return .moved
        }
        if old == nil, !replacement.isHome, let anchor {
            // Added where `order` has it: only the workspaces after it move.
            let target = anchor.target()
            current.workspaces.insert(replacement, at: target)
            fixSlots(current, from: target, through: current.workspaces.count - 1)
            Self.merge(parsed, into: &current)
            return .placed
        }
        guard let old, let slot, replacement.isHome == slot.home else {
            // New, or between home and the list: remove and insert, as a
            // whole-list change.
            let oldHomeIndex = old.flatMap { old in current.homeWorkspaces.firstIndex { $0.id == old.id } }
            let oldIndex = old.flatMap { old in current.workspaces.firstIndex { $0.id == old.id } }
            scannedRows += current.workspaces.count + current.homeWorkspaces.count
            placedRows += current.workspaces.count + current.homeWorkspaces.count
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
        let tabs = rowMetadata?.tabs ?? Set(old.tabs.map(\.id))
        let tabSurfaces = rowMetadata?.surfaces ?? Set(old.tabs.compactMap { current.surfaces[$0.id] })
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
        if let anchor, !slot.home {
            // Moved where `order` has it: only the workspaces between its two places move.
            let target = anchor.target(movingFrom: slot.index)
            if target != slot.index {
                let moved = current.workspaces.remove(at: slot.index)
                current.workspaces.insert(moved, at: target)
                fixSlots(current, from: min(slot.index, target), through: max(slot.index, target))
            }
            return .placed
        }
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

    /// `listedAt`: the workspace's index in the listed workspaces, when its slot gave it.
    private func remove(_ workspace: Workspace, from tree: inout DaemonTree, listedAt: Int? = nil) {
        if let listedAt {
            tree.workspaces.remove(at: listedAt)
        } else {
            scannedRows += tree.workspaces.count + tree.homeWorkspaces.count
            placedRows += tree.workspaces.count + tree.homeWorkspaces.count
            tree.workspaces.removeAll { $0.id == workspace.id }
            tree.homeWorkspaces.removeAll { $0.id == workspace.id }
        }
        // A changed row has already refreshed `metadata`; consume the
        // previous membership captured by apply so removed tabs and groups
        // are purged from the derived dictionaries.
        let rowMetadata = removedMetadata.removeValue(forKey: workspace.id) ?? metadata[workspace.id]
        let tabs = rowMetadata?.tabs ?? Set(workspace.tabs.map(\.id))
        let tabSurfaces = rowMetadata?.surfaces ?? Set(workspace.tabs.compactMap { tree.surfaces[$0.id] })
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
        scannedRows += order.count + tree.workspaces.count + tree.homeWorkspaces.count
        placedRows += order.count + tree.workspaces.count + tree.homeWorkspaces.count
        let byID = Dictionary((tree.workspaces + tree.homeWorkspaces).map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        let ordered = order.compactMap { rows[$0] }
        tree.workspaces = ordered.filter { !$0.isHome }.compactMap { byID[$0.key] }
        tree.homeWorkspaces = ordered.filter(\.isHome).compactMap { byID[$0.key] }
    }

    // MARK: Raw lookup helpers

    /// The first row with `key` or `workspace` as its handle, as a scan of
    /// the rows finds it.
    private func rowIndex(workspace: Int?, key: String?) -> Int? {
        let byKey = key.flatMap { keyRows[$0] }
        let byHandle = workspace.flatMap { handleRows[$0] }
        // The indexes follow every insert, remove, move and re-key; one that
        // disagrees with the rows falls back to reading them.
        let stale = byKey.map { rows[$0]?.key != key } == true
            || byHandle.map { rows[$0]?.handle != workspace } == true
        if stale {
            scannedRows += order.count
            return order.first { id in
                guard let row = rows[id] else { return false }
                return (key != nil && row.key == key) || (workspace != nil && row.handle == workspace)
            }
        }
        if let byKey, let byHandle, byKey != byHandle {
            // Two rows: the one a scan meets first.
            scannedRows += order.count
            return order.first { $0 == byKey || $0 == byHandle }
        }
        return byKey ?? byHandle
    }

    private func rowIndex(key: String) -> Int? {
        rowIndex(workspace: nil, key: key)
    }

    private func rowIndex(surface: Int) -> Int? {
        surfaceRows[surface]
    }

    private func rowID(at index: Int) throws -> String {
        guard let row = rows[index] else { throw ProjectionError.needsSnapshot }
        return row.key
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
        scannedRows += order.count
        reindexedRows += order.count
        keyRows = [:]
        handleRows = [:]
        surfaceRows = [:]
        indexesUnique = true
        for id in order {
            guard let row = rows[id] else { continue }
            if keyRows[row.key] == nil { keyRows[row.key] = id } else { indexesUnique = false }
            if let handle = row.handle {
                if handleRows[handle] == nil { handleRows[handle] = id } else { indexesUnique = false }
            }
            for surface in metadata[row.key]?.surfaces ?? [] {
                if surfaceRows[surface] != nil { indexesUnique = false }
                surfaceRows[surface] = id
            }
        }
        rowsReordered = true
    }

    /// Stores a row under a new row ID, not yet in `order` or the indexes.
    private func insertRow(_ row: Row) -> Int {
        let id = nextRowID
        nextRowID += 1
        rows[id] = row
        return id
    }

    /// Indexes a row just placed in `order`: its own entries when it shares nothing with
    /// another row, else a rebuild (which row comes first, or last, depends on the order).
    private func indexAdded(_ id: Int) {
        rowsReordered = true
        guard indexesUnique, let row = rows[id] else { return rebuildRowIndexes() }
        let surfaces = metadata[row.key]?.surfaces ?? []
        guard keyRows[row.key] == nil, row.handle.map({ handleRows[$0] == nil }) ?? true,
              surfaces.allSatisfy({ surfaceRows[$0] == nil }) else { return rebuildRowIndexes() }
        keyRows[row.key] = id
        if let handle = row.handle { handleRows[handle] = id }
        for surface in surfaces { surfaceRows[surface] = id }
    }

    /// Drops a row (its metadata already removed) from `order`, the rows and the indexes.
    private func removeRow(_ id: Int, surfaces: Set<Int>) {
        let row = rows.removeValue(forKey: id)
        if let position = order.firstIndex(of: id) { order.remove(at: position) }
        guard indexesUnique, let row else { return rebuildRowIndexes() }
        rowsReordered = true
        if keyRows[row.key] == id { keyRows.removeValue(forKey: row.key) }
        if let handle = row.handle, handleRows[handle] == id { handleRows.removeValue(forKey: handle) }
        for surface in surfaces where surfaceRows[surface] == id { surfaceRows.removeValue(forKey: surface) }
    }

    /// Moves a row to `target` in `order`, clamped as an insert clamps it. The indexes name row
    /// IDs, so they stay.
    @discardableResult
    private func moveRow(_ id: Int, to target: Int) -> Int? {
        guard let position = order.firstIndex(of: id) else { return nil }
        order.remove(at: position)
        let placed = min(max(target, 0), order.count)
        order.insert(id, at: placed)
        rowsReordered = true
        return placed
    }

    /// Sets the slots of the listed workspaces `start...end`, the ones a placement shifted.
    private func fixSlots(_ tree: DaemonTree, from start: Int, through end: Int) {
        guard start <= end, end < tree.workspaces.count else { return }
        for index in start...end {
            treeSlots[tree.workspaces[index].id] = TreeSlot(home: false, index: index)
        }
        placedRows += end - start + 1
    }

    /// Where the row at `position` in `order` goes in the listed workspaces, read from the
    /// nearest listed row before it. Nil when that row has no slot in `tree` (a row with no
    /// workspace): then `reorder` places it.
    private func anchor(before position: Int, in tree: DaemonTree) -> Anchor? {
        var index = min(position, order.count) - 1
        while index >= 0 {
            guard let row = rows[order[index]] else { return nil }
            index -= 1
            if row.isHome { continue }
            guard let slot = treeSlots[row.key], !slot.home, slot.index < tree.workspaces.count,
                  tree.workspaces[slot.index].id == row.key else { return nil }
            return .after(slot.index)
        }
        return .first
    }

    func setPlacesIncrementally(_ on: Bool) { placesIncrementally = on }

    private func rebuildTreeSlots(_ tree: DaemonTree) {
        scannedRows += tree.workspaces.count + tree.homeWorkspaces.count
        placedRows += tree.workspaces.count + tree.homeWorkspaces.count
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
        placedRows += tree.workspaces.count + tree.homeWorkspaces.count
        if let index = tree.workspaces.firstIndex(where: { $0.id == id }) { return TreeSlot(home: false, index: index) }
        return tree.homeWorkspaces.firstIndex { $0.id == id }.map { TreeSlot(home: true, index: $0) }
    }

    private static func workspace(at slot: TreeSlot, in tree: DaemonTree) -> Workspace {
        slot.home ? tree.homeWorkspaces[slot.index] : tree.workspaces[slot.index]
    }

    private func refreshMetadata(for id: String, at index: Int) {
        guard let row = rows[index] else { return }
        let old = setMetadata(Self.metadata(for: row.value), for: id)
        let next = metadata[id]
        for surface in old?.surfaces ?? [] where next?.surfaces.contains(surface) == false {
            surfaceRows.removeValue(forKey: surface)
        }
        for surface in next?.surfaces ?? [] {
            // Another row lists it too: which one a rebuild names depends on the order.
            if let holder = surfaceRows[surface], holder != index { indexesUnique = false }
            surfaceRows[surface] = index
        }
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

fileprivate extension WorkspaceProjection.Row {
    mutating func setTitle(surface: Int, title: String) {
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
