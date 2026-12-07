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
