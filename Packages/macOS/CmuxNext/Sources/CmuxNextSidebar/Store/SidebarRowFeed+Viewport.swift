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
            let disarmed = entries.keys.filter { id in entries[id].map { !$0.armed && !dirty.contains(id) } ?? false }
            guard !disarmed.isEmpty else { return }
            var changed: [SidebarWorkspace] = []
            for (entry, var row) in map(disarmed) where row != entry.row {
                row.contentVersion = .init(contentVersionSeq)
                contentVersionSeq &+= 1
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
        // 2. Map & arm any newly visible entry that was previously deferred off screen.
        let toWake = activeIDs.filter { id in entries[id].map { !$0.armed } ?? false }
        guard !toWake.isEmpty else { return }
        var changed: [SidebarWorkspace] = []
        for (entry, var row) in map(Array(toWake)) where row != entry.row {
            row.contentVersion = .init(contentVersionSeq)
            contentVersionSeq &+= 1
            entry.row = row
            changed.append(row)
        }
        if !changed.isEmpty { onChange?(changed) }
    }

    /// Number of currently armed `withObservationTracking` entries (tests & diagnostics).
    public var armedRowCount: Int { armedIDs.count }
}
