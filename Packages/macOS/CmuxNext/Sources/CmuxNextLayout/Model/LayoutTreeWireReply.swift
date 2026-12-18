import CoreGraphics

nonisolated struct LayoutTreeWireOps: Decodable {
    var visits: UInt64
    var minimumUpdates: UInt64
    var frameApplies: UInt64
}

nonisolated struct LayoutTreeWireReply: Decodable {
    var panes: [LayoutTreeWirePaneChange]
    var dividers: [LayoutTreeWireDivider]
    var removedPanes: [PaneID]
    var removedDividers: [SplitID]
    var generation: UInt64
    var ops: LayoutTreeWireOps

    static let empty = LayoutTreeWireReply(panes: [], dividers: [], removedPanes: [], removedDividers: [], generation: 0,
                                            ops: LayoutTreeWireOps(visits: 0, minimumUpdates: 0, frameApplies: 0))

    private init(panes: [LayoutTreeWirePaneChange], dividers: [LayoutTreeWireDivider], removedPanes: [PaneID],
                 removedDividers: [SplitID], generation: UInt64, ops: LayoutTreeWireOps) {
        self.panes = panes
        self.dividers = dividers
        self.removedPanes = removedPanes
        self.removedDividers = removedDividers
        self.generation = generation
        self.ops = ops
    }

    func applying(to geometry: ScreenGeometry, viewport: CGSize, seeded: Bool) -> ScreenGeometry? {
        guard removedPanes.isEmpty, removedDividers.isEmpty else { return nil }
        var next = geometry
        if seeded {
            let paneIDs = Set(panes.map(\.pane))
            guard paneIDs == Set(next.panes.keys) else { return nil }
            let dividerIDs = Set(dividers.map(\.id))
            guard dividerIDs == Set(next.dividers.map(\.id)) else { return nil }
        }
        for change in panes {
            guard next.panes[change.pane] != nil else { return nil }
            next.panes[change.pane] = change.rect.cgRect
        }
        var changed = Dictionary(uniqueKeysWithValues: dividers.map { ($0.id, $0.geometry) })
        let existingDividerIDs = Set(next.dividers.map(\.id))
        guard Set(changed.keys).isSubset(of: existingDividerIDs) else { return nil }
        next.dividers = next.dividers.map { changed.removeValue(forKey: $0.id) ?? $0 }
        guard changed.isEmpty else { return nil }
        if !seeded {
            next.viewport = viewport
            next.contentWidth = viewport.width
            next.stripWidth = viewport.width
            next.stripHeight = viewport.height
            next.uncoveredMaxX = viewport.width
            next.uncoveredMaxY = viewport.height
            next.clipMaxX = viewport.width
            next.clipMaxY = viewport.height
        }
        return next
    }
}

nonisolated struct LayoutTreeWireFreeReply: Decodable {
    var removed: Bool
}
