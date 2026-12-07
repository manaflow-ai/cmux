import Foundation

/// Equalizes the maximal contiguous same-axis split chain directly above a newly inserted leaf,
/// mirroring `cmux-tui-core`'s `highest_same_axis_split_above_pane` bottom-up walk: stops at the
/// first perpendicular split so outer splits across perpendicular boundaries are never rewritten.
enum ProvisionalSplitEqualizer {
    static func equalizeChain(in node: LayoutNode, containing leaf: PaneID, direction: SplitDirection) -> LayoutNode {
        let walked = walkBottomUp(node, containing: leaf, direction: direction)
        guard walked.found else { return node }
        if walked.contiguousSameAxis {
            return equalizeWholeChain(walked.node, direction: direction).node
        }
        return walked.node
    }

    private static func walkBottomUp(
        _ node: LayoutNode,
        containing leaf: PaneID,
        direction: SplitDirection
    ) -> (node: LayoutNode, found: Bool, contiguousSameAxis: Bool) {
        switch node {
        case .leaf(let pane):
            let hit = pane == leaf
            return (node, hit, hit)
        case .stack(let panes, _):
            let hit = panes.contains(leaf)
            return (node, hit, hit)
        case .split(let id, let resourceID, let dir, let ratio, let a, let b):
            if a.paneIDs.contains(leaf) {
                let child = walkBottomUp(a, containing: leaf, direction: direction)
                guard child.found else { return (node, false, false) }
                if dir == direction && child.contiguousSameAxis {
                    return (.split(id: id, resourceID: resourceID, direction: dir, ratio: ratio, a: child.node, b: b), true, true)
                }
                let finalA = child.contiguousSameAxis ? equalizeWholeChain(child.node, direction: direction).node : child.node
                return (.split(id: id, resourceID: resourceID, direction: dir, ratio: ratio, a: finalA, b: b), true, false)
            }
            if b.paneIDs.contains(leaf) {
                let child = walkBottomUp(b, containing: leaf, direction: direction)
                guard child.found else { return (node, false, false) }
                if dir == direction && child.contiguousSameAxis {
                    return (.split(id: id, resourceID: resourceID, direction: dir, ratio: ratio, a: a, b: child.node), true, true)
                }
                let finalB = child.contiguousSameAxis ? equalizeWholeChain(child.node, direction: direction).node : child.node
                return (.split(id: id, resourceID: resourceID, direction: dir, ratio: ratio, a: a, b: finalB), true, false)
            }
            return (node, false, false)
        case .unknown:
            return (node, false, false)
        }
    }

    /// The split of `tree` whose one side is the leaf `closed`: its direction and the other side's panes, the ones
    /// that take the room when `closed` leaves (`surviving_chain_panes_for_closed` for one closed pane and no stack).
    /// Nil when `closed` is not a leaf of a split of `tree`.
    static func closedChain(of closed: PaneID, in tree: LayoutNode) -> (axis: SplitDirection, surviving: Set<PaneID>)? {
        guard case .split(_, _, let direction, _, let a, let b) = tree else { return nil }
        if a == .leaf(closed) { return (direction, Set(b.paneIDs)) }
        if b == .leaf(closed) { return (direction, Set(a.paneIDs)) }
        return closedChain(of: closed, in: a) ?? closedChain(of: closed, in: b)
    }

    /// Equalizes the maximal contiguous `axis` chain at and above the smallest subtree of `node` holding every pane
    /// of `surviving`: what a close with `close_sizing.even` does to the chain a closed pane left
    /// (`highest_same_axis_split_above_set` and `equalize_subtree`). `node` as it is when it does not hold them all.
    static func equalizeChain(in node: LayoutNode, around surviving: Set<PaneID>, axis: SplitDirection) -> LayoutNode {
        guard !surviving.isEmpty, surviving.isSubset(of: node.paneIDs) else { return node }
        let walked = walkDown(node, to: surviving, axis: axis)
        return walked.contiguous ? equalizeWholeChain(walked.node, direction: axis).node : walked.node
    }

    /// `node` with the chain equalized where it ends below `node`; `contiguous`: the chain reaches `node`'s parent.
    private static func walkDown(_ node: LayoutNode, to surviving: Set<PaneID>, axis: SplitDirection) -> (node: LayoutNode, contiguous: Bool) {
        guard case .split(let id, let resourceID, let dir, let ratio, let a, let b) = node else { return (node, true) }
        let inA = surviving.isSubset(of: a.paneIDs)
        // The smallest subtree that holds them all: the chain starts here (or at its parent, when this is not `axis`).
        guard inA || surviving.isSubset(of: b.paneIDs) else { return (node, true) }
        let child = walkDown(inA ? a : b, to: surviving, axis: axis)
        // A perpendicular split ends the chain below it: equalize what is below, and nothing above.
        let side = child.contiguous && dir != axis ? equalizeWholeChain(child.node, direction: axis).node : child.node
        return (.split(id: id, resourceID: resourceID, direction: dir, ratio: ratio, a: inA ? side : a, b: inA ? b : side),
                child.contiguous && dir == axis)
    }

    private static func equalizeWholeChain(_ node: LayoutNode, direction: SplitDirection) -> (node: LayoutNode, weight: Int) {
        guard case let .split(id, resourceID, dir, _, a, b) = node, dir == direction else {
            return (node, 1)
        }
        let left = equalizeWholeChain(a, direction: direction)
        let right = equalizeWholeChain(b, direction: direction)
        let total = left.weight + right.weight
        let ratio = min(max(Double(left.weight) / Double(max(total, 1)), 0.05), 0.95)
        return (.split(id: id, resourceID: resourceID, direction: dir, ratio: ratio, a: left.node, b: right.node), total)
    }
}
