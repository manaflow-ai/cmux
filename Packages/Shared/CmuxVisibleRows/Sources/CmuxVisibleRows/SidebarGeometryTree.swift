public import CoreGraphics
import Foundation

/// Order-64 parametric prefix-sum B-tree over sidebar rows (Chrome/Zed sum-tree pattern).
///
/// Each internal node stores additive counts of row kinds, status lines/blocks, progress bars,
/// gaps, navigable rows, and sticky headers:
/// - `totalHeight(with:)` is **O(1)** for any density/scale metrics (instant density switches at 1M rows).
/// - `yOffset`, `frame`, `index(atY:)`, `visibleRange`, `nthNavigableIndex`, and `stickyHeaderIndex` are **O(log_64 W)**.
/// - `insert`, `remove`, `replace`, and `replaceSubrange` are **O(log_64 W + k)** with zero `vDSP` shifts.
public struct SidebarGeometryTree<ID: Hashable & Sendable>: Equatable, Sendable {
    public struct Summary: Equatable, Hashable, Sendable {
        public var count = 0
        public var navigableCount = 0
        public var stickyHeaderCount = 0
        public var oneLineRows = 0
        public var twoLineRows = 0
        public var threeLineRows = 0
        public var sectionHeaders = 0
        public var emptyRows = 0
        public var statusLines = 0
        public var statusBlocks = 0
        public var progressBars = 0
        public var rowGaps = 0
        public var sectionGaps = 0
        public var fixedHeight: CGFloat = 0

        public static var zero: Summary { Summary() }
        public init() {}

        init(leaf: SidebarGeometryLeaf<ID>) {
            count = 1
            navigableCount = leaf.isNavigable ? 1 : 0
            stickyHeaderCount = leaf.isStickyHeader ? 1 : 0
            switch leaf.kind {
            case .oneLine: oneLineRows = 1
            case .twoLine: twoLineRows = 1
            case .threeLine: threeLineRows = 1
            case .sectionHeader: sectionHeaders = 1
            case .emptyRow: emptyRows = 1
            case .fixed(let h): fixedHeight = h
            }
            statusLines = Int(leaf.statusLines)
            statusBlocks = Int(leaf.statusBlocks)
            progressBars = leaf.hasProgressBar ? 1 : 0
            rowGaps = leaf.rowGapAfter ? 1 : 0
            sectionGaps = leaf.sectionGapAfter ? 1 : 0
            fixedHeight += leaf.fixedDelta + leaf.extraGapAfter
        }

        mutating func add(_ other: Summary) {
            count += other.count; navigableCount += other.navigableCount; stickyHeaderCount += other.stickyHeaderCount
            oneLineRows += other.oneLineRows; twoLineRows += other.twoLineRows; threeLineRows += other.threeLineRows
            sectionHeaders += other.sectionHeaders; emptyRows += other.emptyRows
            statusLines += other.statusLines; statusBlocks += other.statusBlocks; progressBars += other.progressBars
            rowGaps += other.rowGaps; sectionGaps += other.sectionGaps; fixedHeight += other.fixedHeight
        }

        public func span(with m: SidebarGeometryMetrics) -> CGFloat {
            CGFloat(oneLineRows) * m.oneLineHeight + CGFloat(twoLineRows) * m.twoLineHeight
                + CGFloat(threeLineRows) * m.threeLineHeight + CGFloat(sectionHeaders) * m.sectionHeaderHeight
                + CGFloat(emptyRows) * m.emptyRowHeight + CGFloat(statusLines) * m.statusLineHeight
                + CGFloat(statusBlocks) * m.statusBlockHeight + CGFloat(progressBars) * m.progressBarHeight
                + CGFloat(rowGaps) * m.rowSpacing + CGFloat(sectionGaps) * m.sectionSpacing + fixedHeight
        }
    }

    enum Node: Equatable, Sendable {
        case leaf(Summary, [SidebarGeometryLeaf<ID>])
        case branch(Summary, [Node])

        var summary: Summary {
            switch self {
            case .leaf(let s, _), .branch(let s, _): s
            }
        }
    }

    static var maxChildren: Int { 64 }
    static var minChildren: Int { 32 }

    var root: Node?
    /// Whether the first row begins at `metrics.topPadding` (`true`, standard sections) or `0` (`false`, leading `.block`).
    public var leadingTopPadding = true

    public init(leadingTopPadding: Bool = true) { root = nil; self.leadingTopPadding = leadingTopPadding }
    public init(_ items: [SidebarGeometryLeaf<ID>], leadingTopPadding: Bool = true) {
        self.leadingTopPadding = leadingTopPadding
        root = Self.buildTree(items)
    }

    public var count: Int { root?.summary.count ?? 0 }
    public var isEmpty: Bool { count == 0 }
    public var navigableCount: Int { root?.summary.navigableCount ?? 0 }
    public var summary: Summary { root?.summary ?? .zero }

    private func topOffset(with m: SidebarGeometryMetrics) -> CGFloat { leadingTopPadding ? m.topPadding : 0 }

    public func totalHeight(with m: SidebarGeometryMetrics) -> CGFloat {
        guard let root else { return 0 }
        return topOffset(with: m) + root.summary.span(with: m) + m.bottomPadding
    }

    public func leaf(at index: Int) -> SidebarGeometryLeaf<ID>? {
        guard index >= 0, index < count, let root else { return nil }
        return Self.leaf(at: index, in: root)
    }

    public func yOffset(at index: Int, metrics m: SidebarGeometryMetrics) -> CGFloat {
        let top = topOffset(with: m)
        guard index >= 0, index < count, let root else { return top }
        return top + Self.prefixSpan(before: index, in: root, metrics: m)
    }

    public func frame(at index: Int, metrics m: SidebarGeometryMetrics) -> (y: CGFloat, height: CGFloat)? {
        guard index >= 0, index < count, let root else { return nil }
        let (prefix, leaf) = Self.prefixAndLeaf(at: index, in: root, metrics: m)
        return (topOffset(with: m) + prefix, leaf.rowHeight(with: m))
    }

    public func firstIndex(endingAfter y: CGFloat, metrics m: SidebarGeometryMetrics) -> Int {
        guard let root, count > 0 else { return 0 }
        let rel = y - topOffset(with: m)
        if rel <= 0 { return 0 }
        if rel >= root.summary.span(with: m) { return count }
        return Self.lowerBound(targetY: rel, in: root, metrics: m)
    }

    public func index(atY y: CGFloat, metrics m: SidebarGeometryMetrics) -> Int? {
        guard count > 0, y >= topOffset(with: m) else { return nil }
        let i = firstIndex(endingAfter: y, metrics: m)
        guard i < count, let (rowY, rowH) = frame(at: i, metrics: m) else { return nil }
        if y < rowY { return nil }
        if y < rowY + rowH { return i }
        guard i + 1 < count, let leaf = leaf(at: i) else { return nil }
        let gap = leaf.gapAfter(with: m)
        guard gap > 0, gap <= m.rowSpacing else { return nil }
        return y < rowY + rowH + gap / 2 ? i : i + 1
    }

    public func visibleRange(minY: CGFloat, maxY: CGFloat, metrics m: SidebarGeometryMetrics) -> Range<Int> {
        guard count > 0, maxY > minY else { return 0..<0 }
        var lower = firstIndex(endingAfter: minY, metrics: m)
        if lower > 0, let (py, ph) = frame(at: lower - 1, metrics: m), py + ph > minY { lower -= 1 }
        var upper = firstIndex(endingAfter: maxY, metrics: m)
        if upper < count, let (uy, _) = frame(at: upper, metrics: m), uy < maxY { upper += 1 }
        return max(0, min(lower, count))..<max(max(0, min(lower, count)), min(upper, count))
    }

    public func nthNavigableIndex(_ n: Int) -> Int? {
        guard n >= 0, let root, n < root.summary.navigableCount else { return nil }
        return Self.nthNavigable(n, in: root)
    }

    public func stickyHeaderIndex(atOrBefore index: Int) -> Int? {
        guard count > 0, index >= 0, let root else { return nil }
        return Self.lastStickyHeader(atOrBefore: min(index, count - 1), in: root)
    }

    public func allLeaves() -> [SidebarGeometryLeaf<ID>] {
        guard let root else { return [] }
        var out: [SidebarGeometryLeaf<ID>] = []
        out.reserveCapacity(count)
        Self.collect(range: 0..<count, from: root, into: &out)
        return out
    }

    public func forEachFrame(metrics m: SidebarGeometryMetrics, _ body: (Int, CGFloat, CGFloat) -> Void) {
        guard let root else { return }
        var idx = 0, y = topOffset(with: m)
        Self.visitFrames(in: root, metrics: m, index: &idx, y: &y, body)
    }

    private static func visitFrames(
        in node: Node, metrics m: SidebarGeometryMetrics, index: inout Int, y: inout CGFloat,
        _ body: (Int, CGFloat, CGFloat) -> Void
    ) {
        switch node {
        case .leaf(_, let items):
            for leaf in items {
                let h = leaf.rowHeight(with: m)
                body(index, y, h)
                y += h + leaf.gapAfter(with: m)
                index += 1
            }
        case .branch(_, let children):
            for child in children { visitFrames(in: child, metrics: m, index: &index, y: &y, body) }
        }
    }

    // MARK: Query Descent Helpers

    private static func leaf(at index: Int, in node: Node) -> SidebarGeometryLeaf<ID> {
        switch node {
        case .leaf(_, let items): return items[index]
        case .branch(_, let children):
            var rem = index
            for child in children {
                let c = child.summary.count
                if rem < c { return leaf(at: rem, in: child) }
                rem -= c
            }
            return leaf(at: max(0, rem - 1), in: children[children.count - 1])
        }
    }

    private static func prefixSpan(before index: Int, in node: Node, metrics m: SidebarGeometryMetrics) -> CGFloat {
        switch node {
        case .leaf(_, let items):
            var y: CGFloat = 0
            for i in 0..<min(index, items.count) { y += items[i].totalSpan(with: m) }
            return y
        case .branch(_, let children):
            var rem = index, y: CGFloat = 0
            for child in children {
                let c = child.summary.count
                if rem < c { return y + prefixSpan(before: rem, in: child, metrics: m) }
                y += child.summary.span(with: m); rem -= c
            }
            return y
        }
    }

    private static func prefixAndLeaf(at index: Int, in node: Node, metrics m: SidebarGeometryMetrics) -> (CGFloat, SidebarGeometryLeaf<ID>) {
        switch node {
        case .leaf(_, let items):
            var y: CGFloat = 0
            for i in 0..<index { y += items[i].totalSpan(with: m) }
            return (y, items[index])
        case .branch(_, let children):
            var rem = index, y: CGFloat = 0
            for child in children {
                let c = child.summary.count
                if rem < c { let (sy, f) = prefixAndLeaf(at: rem, in: child, metrics: m); return (y + sy, f) }
                y += child.summary.span(with: m); rem -= c
            }
            let (sy, f) = prefixAndLeaf(at: max(0, rem - 1), in: children[children.count - 1], metrics: m)
            return (y + sy, f)
        }
    }

    private static func lowerBound(targetY: CGFloat, in node: Node, metrics m: SidebarGeometryMetrics) -> Int {
        switch node {
        case .leaf(_, let items):
            var acc: CGFloat = 0
            for (i, item) in items.enumerated() { acc += item.totalSpan(with: m); if acc > targetY { return i } }
            return items.count
        case .branch(_, let children):
            var acc: CGFloat = 0, idx = 0
            for child in children {
                let span = child.summary.span(with: m)
                if acc + span > targetY { return idx + lowerBound(targetY: targetY - acc, in: child, metrics: m) }
                acc += span; idx += child.summary.count
            }
            return idx
        }
    }

    private static func nthNavigable(_ n: Int, in node: Node) -> Int {
        switch node {
        case .leaf(_, let items):
            var seen = 0
            for (i, item) in items.enumerated() where item.isNavigable { if seen == n { return i }; seen += 1 }
            return items.count - 1
        case .branch(_, let children):
            var rem = n, idx = 0
            for child in children {
                let nav = child.summary.navigableCount
                if rem < nav { return idx + nthNavigable(rem, in: child) }
                rem -= nav; idx += child.summary.count
            }
            return idx
        }
    }

    private static func lastStickyHeader(atOrBefore index: Int, in node: Node) -> Int? {
        guard node.summary.stickyHeaderCount > 0 else { return nil }
        switch node {
        case .leaf(_, let items):
            var i = min(index, items.count - 1)
            while i >= 0 { if items[i].isStickyHeader { return i }; i -= 1 }
            return nil
        case .branch(_, let children):
            var offsets: [(start: Int, child: Node)] = [], cursor = 0
            for child in children {
                if cursor > index { break }
                offsets.append((cursor, child)); cursor += child.summary.count
            }
            for entry in offsets.reversed() where entry.child.summary.stickyHeaderCount > 0 {
                let limit = min(index - entry.start, entry.child.summary.count - 1)
                if let found = lastStickyHeader(atOrBefore: limit, in: entry.child) { return entry.start + found }
            }
            return nil
        }
    }
}
