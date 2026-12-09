import CmuxVisibleRows
import CoreGraphics

nonisolated enum SidebarRowGaps {
    enum AfterBlockGap {
        case section, row, none
        func spacing(_ m: SidebarLayoutMetrics) -> CGFloat {
            switch self { case .section: m.sectionSpacing; case .row: m.rowSpacing; case .none: 0 }
        }
    }

    static func pad(_ gaps: inout [UInt8], to count: Int, sectionGapAt idx: Int? = nil) {
        while gaps.count < count { gaps.append(1) }
        if let idx, idx < gaps.count { gaps[idx] |= 2 }
    }

    static func recordSectionGap(_ gaps: inout [UInt8], count: Int, firstSection: Bool, afterBlock: AfterBlockGap) {
        pad(&gaps, to: count)
        guard !firstSection, count > 0, count <= gaps.count else { return }
        switch afterBlock {
        case .section: gaps[count - 1] |= 2
        case .row: gaps[count - 1] |= 1
        case .none: break
        }
    }

    static func splice(_ gaps: inout [UInt8], rows: [SidebarRow], range: Range<Int>, with new: [SidebarRow]) {
        guard gaps.count == rows.count else {
            gaps.removeAll(keepingCapacity: false)
            return
        }
        var trailingSectionBit: UInt8 = 0
        if range.isEmpty {
            if !new.isEmpty, range.lowerBound > 0,
               rows[range.lowerBound - 1].section == new[0].section,
               (gaps[range.lowerBound - 1] & 2) != 0 {
                gaps[range.lowerBound - 1] &= ~2
                trailingSectionBit = 2
            }
        } else {
            trailingSectionBit = gaps[range.upperBound - 1] & 2
        }
        gaps.replaceSubrange(range, with: repeatElement(UInt8(1), count: new.count))
        let lastAffected = range.lowerBound + new.count - 1
        if trailingSectionBit != 0, lastAffected >= 0, lastAffected < gaps.count {
            gaps[lastAffected] |= trailingSectionBit
        }
        if !gaps.isEmpty {
            gaps[gaps.count - 1] &= ~2
        }
    }

    static func equalRows(_ lhs: SidebarLayout, _ rhs: SidebarLayout) -> Bool {
        if lhs.projectedGeometry == nil && rhs.projectedGeometry == nil { return lhs.rows == rhs.rows }
        guard lhs.rows.count == rhs.rows.count else { return false }
        for i in lhs.rows.indices where lhs.resolvedRow(at: i) != rhs.resolvedRow(at: i) { return false }
        return true
    }

    static func hashRows(of layout: SidebarLayout, into hasher: inout Hasher) {
        guard layout.projectedGeometry != nil else { hasher.combine(layout.rows); return }
        hasher.combine(layout.rows.count)
        for i in layout.rows.indices { hasher.combine(layout.resolvedRow(at: i)) }
    }

    static func lastIndex(startingAtOrBefore y: CGFloat, in layout: SidebarLayout,
                          projected p: (tree: SidebarGeometryTree<SidebarRowKey>, metrics: SidebarGeometryMetrics)) -> Int? {
        guard !layout.rows.isEmpty else { return nil }
        var i = min(p.tree.firstIndex(endingAfter: y, metrics: p.metrics), layout.rows.count - 1)
        while i + 1 < layout.rows.count, let f = p.tree.frame(at: i + 1, metrics: p.metrics), f.y <= y { i += 1 }
        while i >= 0, let f = p.tree.frame(at: i, metrics: p.metrics), f.y > y { i -= 1 }
        return i >= 0 ? i : nil
    }

    static func visiblePositions(
        lower: CGFloat, upper: CGFloat,
        projected p: (tree: SidebarGeometryTree<SidebarRowKey>, metrics: SidebarGeometryMetrics)
    ) -> [Int] {
        let range = p.tree.visibleRange(minY: lower, maxY: upper, metrics: p.metrics)
        var positions: [Int] = []
        positions.reserveCapacity(range.count)
        for idx in range {
            guard let f = p.tree.frame(at: idx, metrics: p.metrics) else { continue }
            if f.y + f.height > lower && f.y < upper { positions.append(idx) }
        }
        SidebarPerfCounters.addViewportRows(range.count)
        return positions
    }
}
