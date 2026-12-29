public import CoreGraphics

/// Ratios that give every pane along a split axis an equal share after a
/// split (`layout.splitSizing` = even, plans/cmux-next/column-sizing.md).
public nonisolated enum EvenSplitRatios {
    /// The ratio changes for splitting `pane` along `axis` in `root`: every
    /// split of the same-axis chain that will hold the new split, set so
    /// each cell of that chain (the split pane counting as two) gets an
    /// equal share. The new split itself is 0.5 already. Unchanged splits
    /// are left out.
    /// Run by cmux-layout-reducer (`layout_model_even_split`; `schemas/layout-model/vectors.json`).
    public static func changes(splitting pane: PaneID, axis: SplitAxis, in root: SplitNode) -> [SplitRatioChange] {
        struct Request: Encodable { var root: SplitNode, pane: PaneID, axis: SplitAxis }
        let reply: Reply? = LayoutRules.call("layout_model_even_split", Request(root: root, pane: pane, axis: axis))
        return reply?.changes ?? []
    }

    struct Reply: Decodable { var changes: [SplitRatioChange] }

    /// The ratio changes that give every cell of the same-axis chain under `top` an equal share
    /// (a close, `pane_close_split_changes`). Unchanged splits are left out.
    public static func changes(equalizing top: SplitNode, axis: SplitAxis) -> [SplitRatioChange] {
        var counts: [(a: Int, b: Int)] = []
        _ = collectCellCounts(top, axis: axis, into: &counts)
        var result: [SplitRatioChange] = []
        result.reserveCapacity(counts.count)
        var cursor = 0
        emitEqualized(top, axis: axis, counts: counts, cursor: &cursor, into: &result)
        return result
    }

    /// The ratio changes that give every cell of the same-axis chain holding `split` an equal share: the chain's top is
    /// the highest ancestor reached through splits of `split`'s axis alone, so the panes on both sides of the divider and
    /// their same-axis neighbours (above it and below it in the tree) all end even (a divider's double-click, #57175).
    /// Perpendicular subtrees count as one cell and keep their own ratios. Unchanged splits are left out; empty when
    /// `split` is not in `root`.
    public static func changes(equalizingChainOf split: SplitID, in root: SplitNode) -> [SplitRatioChange] {
        guard let top = chainTop(of: split, in: root), case let .split(_, axis, _, _, _) = top else { return [] }
        return changes(equalizing: top, axis: axis)
    }

    /// The highest split of the same-axis chain holding `split`: the highest ancestor reached through splits of
    /// `split`'s axis alone (`split` itself when its parent splits across). Nil when `split` is not in `root`.
    public static func chainTop(of split: SplitID, in root: SplitNode) -> SplitNode? {
        var path: [SplitNode] = []
        guard splitPath(to: split, in: root, path: &path), case let .split(_, axis, _, _, _)? = path.last else { return nil }
        var top = path.removeLast()
        while case let .split(_, parentAxis, _, _, _)? = path.last, parentAxis == axis { top = path.removeLast() }
        return top
    }

    /// The ratio changes that give every cell of the same-axis chain under `top` an equal extent on screen, `extent`
    /// points along `top`'s axis (the container `SplitGeometry` lays `top` out in). Leaf counts alone (the overload
    /// above) are even only while every cell fits its even share: a cell whose panes need more (a perpendicular
    /// stack holding a row of panes, `SplitGeometry.minimumSize`) is clamped to its minimum by the layout and its
    /// sibling alone gave up the difference, so the other cells ended uneven (#57175). Here a cell that needs more
    /// than an even share keeps its minimum and every other cell shares the rest equally; the dividers inside the
    /// chain are counted too. Falls back to leaf counts when the panes cannot all fit (the layout then shares by
    /// minimums). A change that moves no divider by a quarter point or more is left out.
    public static func changes(equalizing top: SplitNode, extent: CGFloat, style: LayoutStyle) -> [SplitRatioChange] {
        guard case let .split(_, axis, _, _, _) = top else { return [] }
        let cells = chainCells(top, axis: axis)
        let divider = style.dividerThickness(for: axis)
        let content = extent - divider * CGFloat(cells.count - 1)
        let minimums = cells.map { SplitGeometry.minimumSize(of: $0, style: style).extent(along: axis) }
        guard content > 0, minimums.reduce(0, +) <= content + 0.5 else { return changes(equalizing: top, axis: axis) }
        var sizes = evenShares(of: content, minimums: minimums)[...]
        var result: [SplitRatioChange] = []
        _ = place(top, axis: axis, divider: divider, sizes: &sizes, into: &result)
        return result
    }

    /// `total` shared as evenly as `minimums` allow: a share under a minimum is raised to it and the others share what
    /// is left equally (water filling). The minimums must fit in `total`.
    static func evenShares(of total: CGFloat, minimums: [CGFloat]) -> [CGFloat] {
        let count = minimums.count
        guard count > 0 else { return [] }
        var held = Array(repeating: false, count: count)
        var freeCount = count
        // Each pass holds one more share at least, or answers: `count + 1` passes always answer.
        for _ in 0...count {
            guard freeCount > 0 else { return minimums }
            var heldSum: CGFloat = 0
            for index in 0..<count where held[index] { heldSum += minimums[index] }
            let share = (total - heldSum) / CGFloat(freeCount)
            var raisedAny = false
            for index in 0..<count where !held[index] && minimums[index] > share {
                held[index] = true
                freeCount -= 1
                raisedAny = true
            }
            if !raisedAny {
                var result = Array(repeating: share, count: count)
                for index in 0..<count where held[index] { result[index] = minimums[index] }
                return result
            }
        }
        return minimums
    }

    /// The cells of the same-axis chain under `node`, leading first: its leaves and perpendicular subtrees.
    private static func chainCells(_ node: SplitNode, axis: SplitAxis) -> [SplitNode] {
        var result: [SplitNode] = []
        collectChainCells(node, axis: axis, into: &result)
        return result
    }

    private static func collectChainCells(_ node: SplitNode, axis: SplitAxis, into result: inout [SplitNode]) {
        guard case let .split(_, nodeAxis, _, a, b) = node, nodeAxis == axis else {
            result.append(node)
            return
        }
        collectChainCells(a, axis: axis, into: &result)
        collectChainCells(b, axis: axis, into: &result)
    }

    /// Lays the chain under `node` out from its cells' `sizes` (taken leading first) and returns its extent: each
    /// split's ratio is its leading side's extent over both sides' (`SplitGeometry` gives `ratio` of the extent less
    /// the divider to side a).
    private static func place(_ node: SplitNode, axis: SplitAxis, divider: CGFloat, sizes: inout ArraySlice<CGFloat>,
                              into result: inout [SplitRatioChange]) -> CGFloat {
        guard case let .split(id, nodeAxis, ratio, a, b) = node, nodeAxis == axis else { return sizes.popFirst() ?? 0 }
        let first = place(a, axis: axis, divider: divider, sizes: &sizes, into: &result)
        let second = place(b, axis: axis, divider: divider, sizes: &sizes, into: &result)
        let available = first + second
        guard available > 0 else { return divider }
        let even = Double(first / available)
        if abs(even - ratio) * Double(available) >= 0.25 { result.append(SplitRatioChange(split: id, ratio: even)) }
        return available + divider
    }

    /// Fills `path` with the split nodes from `node` down to `split` itself.
    private static func splitPath(to split: SplitID, in node: SplitNode, path: inout [SplitNode]) -> Bool {
        guard case let .split(id, _, _, a, b) = node else { return false }
        path.append(node)
        if id == split || splitPath(to: split, in: a, path: &path) || splitPath(to: split, in: b, path: &path) { return true }
        path.removeLast()
        return false
    }

    private static func collectCellCounts(_ node: SplitNode, axis: SplitAxis, into counts: inout [(a: Int, b: Int)]) -> Int {
        guard case let .split(_, nodeAxis, _, a, b) = node, nodeAxis == axis else { return 1 }
        let slot = counts.count
        counts.append((0, 0))
        let countA = collectCellCounts(a, axis: axis, into: &counts)
        let countB = collectCellCounts(b, axis: axis, into: &counts)
        counts[slot] = (countA, countB)
        return countA + countB
    }

    private static func emitEqualized(_ node: SplitNode, axis: SplitAxis, counts: [(a: Int, b: Int)], cursor: inout Int,
                                      into result: inout [SplitRatioChange]) {
        guard case let .split(id, nodeAxis, ratio, a, b) = node, nodeAxis == axis else { return }
        let pair: (a: Int, b: Int)
        if cursor < counts.count {
            pair = counts[cursor]
            cursor += 1
        } else {
            pair = (a.cellCount(along: axis), b.cellCount(along: axis))
        }
        let wa = Double(pair.a), wb = Double(pair.b)
        let even = wa / (wa + wb)
        if abs(even - ratio) > 1e-6 { result.append(SplitRatioChange(split: id, ratio: even)) }
        emitEqualized(a, axis: axis, counts: counts, cursor: &cursor, into: &result)
        emitEqualized(b, axis: axis, counts: counts, cursor: &cursor, into: &result)
    }
}

/// One split's new ratio.
public nonisolated struct SplitRatioChange: Hashable, Sendable, Decodable {
    public var split: SplitID
    public var ratio: Double

    public init(split: SplitID, ratio: Double) {
        self.split = split
        self.ratio = ratio
    }
}
