import Foundation

extension SidebarRowFeed {
    /// Minimum listed workspace count before viewport virtualization disarms off-screen row observations.
    /// Small lists and unit tests below this threshold keep eager observations unchanged.
    public static let virtualizationThreshold = 80

    /// Updates the set of visible/active workspace IDs (from `SidebarListView.realizationRect()` +
    /// selected/hovered/renaming rows). When the feed holds more than ``virtualizationThreshold`` rows,
    /// off-screen entries disarm their `withObservationTracking` registrations in **O(visible)**
    /// (0 live observations for off-screen rows) and map/arm lazily when scrolled into view.
    public func setViewport(_ activeIDs: Set<WorkspaceID>?) {
        viewportIDs = activeIDs
        guard let activeIDs, entries.count > Self.virtualizationThreshold else {
            // Virtualization disabled or list shrank below threshold: re-arm any disarmed entries.
            offscreenDirty.removeAll(keepingCapacity: true)
            let disarmed = entries.keys.filter { id in entries[id].map { !$0.armed && !dirty.contains(id) } ?? false }
            guard !disarmed.isEmpty else { return }
            var changed: [SidebarWorkspace] = []
            for (entry, var row) in map(disarmed) where row != entry.row {
                row.contentVersion = nextContentVersion()
                entry.row = row
                changed.append(row)
            }
            if !changed.isEmpty { onChange?(changed) }
            return
        }
        // 1. Disarm only previously armed entries that scrolled off screen: O(visible), never O(W).
        let toDisarm = armedIDs.filter { !activeIDs.contains($0) }
        for id in toDisarm {
            armedIDs.remove(id)
            if let entry = entries[id], entry.armed || entry.lingering { disarm(entry) }
            dirty.remove(id)
        }
        // Also preserve entries that fired `markDirty` right before scrolling off screen (already out of `armedIDs`)
        // by routing them through the unarmed off-screen queue instead of dropping their last transition.
        let staleDirty = dirty.filter { !activeIDs.contains($0) }
        for id in staleDirty {
            dirty.remove(id)
            if let entry = entries[id], entry.armed || entry.lingering { disarm(entry) }
            offscreenDirty.insert(id)
        }
        if !staleDirty.isEmpty { scheduleFlushIfNeeded() }
        // 2. Map & arm any newly visible entry that was previously deferred off screen.
        let toWake = activeIDs.filter { id in entries[id].map { !$0.armed } ?? false }
        guard !toWake.isEmpty else { return }
        for id in toWake {
            dirty.remove(id)
            offscreenDirty.remove(id)
        }
        var changed: [SidebarWorkspace] = []
        for (entry, var row) in map(Array(toWake)) where row != entry.row {
            row.contentVersion = nextContentVersion()
            entry.row = row
            changed.append(row)
        }
        if !changed.isEmpty { onChange?(changed) }
    }

    func nextContentVersion() -> SidebarWorkspace.ContentVersion {
        let out = contentVersionSeq == 0 ? 1 : contentVersionSeq
        contentVersionSeq = out &+ 1
        return .init(out)
    }

    func disarmOffscreen(_ ids: [WorkspaceID], keeping vp: Set<WorkspaceID>) {
        for id in ids where !vp.contains(id) {
            if let entry = entries[id] { disarm(entry) }
            armedIDs.remove(id)
        }
    }

    func mapUnarmed(_ ids: [WorkspaceID]) -> [(Entry, SidebarWorkspace)] {
        var seen = Set<WorkspaceID>(), picked: [(id: WorkspaceID, entry: Entry)] = []
        for id in ids where seen.insert(id).inserted {
            guard let entry = entries[id], !entry.armed else { continue }
            SidebarPerfCounters.add(.rowMaps)
            picked.append((id, entry))
        }
        guard !picked.isEmpty else { return [] }
        let rows = Make.rows(picked.map(\.entry.make))
        return zip(picked, rows).compactMap { pick, row in
            pick.entry.unmapped = row == nil
            return row.map { (pick.entry, $0) }
        }
    }

    func flushMapped(ids: Set<WorkspaceID>, pushed: Set<WorkspaceID>, into changed: inout [SidebarWorkspace]) {
        let vp = entries.count > Self.virtualizationThreshold ? viewportIDs : nil
        var toArm: [WorkspaceID] = []
        var offscreenIDs = pushed.filter { id in
            guard let entry = entries[id], !entry.armed else { return false }
            return !(vp?.contains(id) ?? false)
        }
        for id in ids {
            guard let entry = entries[id], !entry.armed else { continue }
            if let vp, !vp.contains(id) {
                if entry.lingering { disarm(entry) }
                armedIDs.remove(id)
                offscreenIDs.insert(id)
                continue
            }
            toArm.append(id)
        }
        let mapped = map(toArm)
        let mappedOffscreen = mapUnarmed(Array(offscreenIDs))
        SidebarPerfCounters.add(.rowFlushes)
        for (entry, var row) in mapped where row != entry.row { row.contentVersion = nextContentVersion(); entry.row = row; changed.append(row) }
        for (entry, var row) in mappedOffscreen where row != entry.row { row.contentVersion = nextContentVersion(); entry.row = row; changed.append(row) }
        SidebarPerfCounters.add(.rowMapsUnchanged, (mapped.count + mappedOffscreen.count) - changed.count)
    }

    /// Schedules an unarmed remap for off-screen listed rows whose underlying daemon or agent-lane state
    /// changed via push-up bus deltas (`DaemonEntityBus` / `AgentLaneStore`), keeping Needs You, search,
    /// and Group-by-Status 100% live while holding 0 `@Observable` tracking registrations for off-screen rows.
    public func markOffscreenChanged(_ ids: some Sequence<WorkspaceID>) {
        var added = false
        for id in ids {
            guard let entry = entries[id], !entry.armed, !entry.parked else { continue }
            if offscreenDirty.insert(id).inserted { added = true }
        }
        if added { scheduleFlushIfNeeded() }
    }

    /// Number of currently armed `withObservationTracking` entries (tests & diagnostics).
    public var armedRowCount: Int { armedIDs.count }
}
