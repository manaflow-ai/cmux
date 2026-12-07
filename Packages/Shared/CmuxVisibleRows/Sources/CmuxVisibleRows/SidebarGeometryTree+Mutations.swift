import CoreGraphics
import Foundation

extension SidebarGeometryTree {
    /// Replaces the leaf at `index` and updates ancestor summaries in O(log W).
    public mutating func replace(at index: Int, with leaf: SidebarGeometryLeaf<ID>) {
        guard index >= 0, index < count, var r = root else { return }
        Self.replaceLeaf(at: index, with: leaf, in: &r)
        root = r
    }

    /// Inserts `leaf` at `index` (`0...count`) in O(log W).
    public mutating func insert(_ leaf: SidebarGeometryLeaf<ID>, at index: Int) {
        let clamped = max(0, min(index, count))
        guard var r = root else {
            root = .leaf(Summary(leaf: leaf), [leaf])
            return
        }
        if let split = Self.insertLeaf(leaf, at: clamped, in: &r) {
            var sum = r.summary
            sum.add(split.summary)
            root = .branch(sum, [r, split])
        } else {
            root = r
        }
    }

    /// Removes and returns the leaf at `index` in O(log W).
    @discardableResult
    public mutating func remove(at index: Int) -> SidebarGeometryLeaf<ID>? {
        guard index >= 0, index < count, var r = root else { return nil }
        let removed = Self.removeLeaf(at: index, in: &r)
        while case .branch(_, let children) = r, children.count == 1 { r = children[0] }
        switch r {
        case .leaf(_, let items) where items.isEmpty: root = nil
        case .branch(_, let children) where children.isEmpty: root = nil
        default: root = r
        }
        return removed
    }

    /// Replaces `range` with `newLeaves` (O(log W) for small edits, bottom-up rebuild for large folds).
    public mutating func replaceSubrange(_ range: Range<Int>, with newLeaves: [SidebarGeometryLeaf<ID>]) {
        let lo = max(0, min(range.lowerBound, count))
        let hi = max(lo, min(range.upperBound, count))
        let removedCount = hi - lo
        if removedCount <= 8 && newLeaves.count <= 8 {
            let overlap = min(removedCount, newLeaves.count)
            for i in 0..<overlap { replace(at: lo + i, with: newLeaves[i]) }
            if newLeaves.count > overlap {
                for i in overlap..<newLeaves.count { insert(newLeaves[i], at: lo + i) }
            } else if removedCount > overlap {
                for _ in overlap..<removedCount { _ = remove(at: lo + overlap) }
            }
            return
        }
        var all: [SidebarGeometryLeaf<ID>] = []
        all.reserveCapacity(count - removedCount + newLeaves.count)
        if let root { Self.collect(range: 0..<lo, from: root, into: &all) }
        all.append(contentsOf: newLeaves)
        if let root { Self.collect(range: hi..<count, from: root, into: &all) }
        root = Self.buildTree(all)
    }

    // MARK: B-Tree Mutation Helpers

    static func summarize(_ items: [SidebarGeometryLeaf<ID>]) -> Summary {
        var s = Summary.zero
        for item in items { s.add(Summary(leaf: item)) }
        return s
    }

    static func summarize(_ nodes: [Node]) -> Summary {
        var s = Summary.zero
        for node in nodes { s.add(node.summary) }
        return s
    }

    static func buildTree(_ items: [SidebarGeometryLeaf<ID>]) -> Node? {
        guard !items.isEmpty else { return nil }
        var level: [Node] = []
        level.reserveCapacity((items.count + maxChildren - 1) / maxChildren)
        var i = 0
        while i < items.count {
            let end = min(i + maxChildren, items.count)
            let chunk = Array(items[i..<end])
            level.append(.leaf(summarize(chunk), chunk))
            i = end
        }
        while level.count > 1 {
            var next: [Node] = []
            next.reserveCapacity((level.count + maxChildren - 1) / maxChildren)
            var j = 0
            while j < level.count {
                let end = min(j + maxChildren, level.count)
                let chunk = Array(level[j..<end])
                next.append(.branch(summarize(chunk), chunk))
                j = end
            }
            level = next
        }
        return level.first
    }

    static func collect(range: Range<Int>, from node: Node, into out: inout [SidebarGeometryLeaf<ID>]) {
        guard !range.isEmpty else { return }
        switch node {
        case .leaf(_, let items):
            let lo = max(0, range.lowerBound), hi = min(items.count, range.upperBound)
            if lo < hi { out.append(contentsOf: items[lo..<hi]) }
        case .branch(_, let children):
            var offset = 0
            for child in children {
                let c = child.summary.count
                let lo = max(range.lowerBound, offset), hi = min(range.upperBound, offset + c)
                if lo < hi { collect(range: (lo - offset)..<(hi - offset), from: child, into: &out) }
                offset += c
                if offset >= range.upperBound { break }
            }
        }
    }

    private static func replaceLeaf(at index: Int, with leaf: SidebarGeometryLeaf<ID>, in node: inout Node) {
        switch node {
        case .leaf(_, var items):
            items[index] = leaf
            node = .leaf(summarize(items), items)
        case .branch(_, var children):
            var rem = index
            for i in children.indices {
                let c = children[i].summary.count
                if rem < c { replaceLeaf(at: rem, with: leaf, in: &children[i]); node = .branch(summarize(children), children); return }
                rem -= c
            }
        }
    }

    private static func insertLeaf(_ leaf: SidebarGeometryLeaf<ID>, at index: Int, in node: inout Node) -> Node? {
        switch node {
        case .leaf(_, var items):
            items.insert(leaf, at: min(index, items.count))
            if items.count <= maxChildren { node = .leaf(summarize(items), items); return nil }
            let mid = items.count / 2
            let left = Array(items[..<mid]), right = Array(items[mid...])
            node = .leaf(summarize(left), left)
            return .leaf(summarize(right), right)
        case .branch(_, var children):
            var rem = index, childIdx = children.count - 1
            for i in children.indices {
                let c = children[i].summary.count
                if rem <= c { childIdx = i; break }
                rem -= c
            }
            if let split = insertLeaf(leaf, at: rem, in: &children[childIdx]) { children.insert(split, at: childIdx + 1) }
            if children.count <= maxChildren { node = .branch(summarize(children), children); return nil }
            let mid = children.count / 2
            let left = Array(children[..<mid]), right = Array(children[mid...])
            node = .branch(summarize(left), left)
            return .branch(summarize(right), right)
        }
    }

    private static func removeLeaf(at index: Int, in node: inout Node) -> SidebarGeometryLeaf<ID> {
        switch node {
        case .leaf(_, var items):
            let removed = items.remove(at: index)
            node = .leaf(summarize(items), items)
            return removed
        case .branch(_, var children):
            var rem = index, childIdx = 0
            for i in children.indices {
                let c = children[i].summary.count
                if rem < c { childIdx = i; break }
                rem -= c
            }
            let removed = removeLeaf(at: rem, in: &children[childIdx])
            if children[childIdx].summary.count == 0 { children.remove(at: childIdx) } else { rebalanceChild(at: childIdx, in: &children) }
            node = .branch(summarize(children), children)
            return removed
        }
    }

    private static func rebalanceChild(at idx: Int, in children: inout [Node]) {
        guard children.count > 1 else { return }
        switch children[idx] {
        case .leaf(_, let items) where items.count < minChildren:
            if idx + 1 < children.count, case .leaf(_, let right) = children[idx + 1] {
                if items.count + right.count <= maxChildren {
                    let merged = items + right; children[idx] = .leaf(summarize(merged), merged); children.remove(at: idx + 1)
                } else if right.count > minChildren {
                    let newItems = items + [right[0]], newRight = Array(right.dropFirst())
                    children[idx] = .leaf(summarize(newItems), newItems)
                    children[idx + 1] = .leaf(summarize(newRight), newRight)
                }
            } else if idx > 0, case .leaf(_, let left) = children[idx - 1] {
                if left.count + items.count <= maxChildren {
                    let merged = left + items; children[idx - 1] = .leaf(summarize(merged), merged); children.remove(at: idx)
                } else if left.count > minChildren, let stolen = left.last {
                    let newLeft = Array(left.dropLast()), newItems = [stolen] + items
                    children[idx - 1] = .leaf(summarize(newLeft), newLeft)
                    children[idx] = .leaf(summarize(newItems), newItems)
                }
            }
        case .branch(_, let sub) where sub.count < minChildren:
            if idx + 1 < children.count, case .branch(_, let right) = children[idx + 1] {
                if sub.count + right.count <= maxChildren {
                    let merged = sub + right; children[idx] = .branch(summarize(merged), merged); children.remove(at: idx + 1)
                } else if right.count > minChildren {
                    let newSub = sub + [right[0]], newRight = Array(right.dropFirst())
                    children[idx] = .branch(summarize(newSub), newSub)
                    children[idx + 1] = .branch(summarize(newRight), newRight)
                }
            } else if idx > 0, case .branch(_, let left) = children[idx - 1] {
                if left.count + sub.count <= maxChildren {
                    let merged = left + sub; children[idx - 1] = .branch(summarize(merged), merged); children.remove(at: idx)
                } else if left.count > minChildren, let stolen = left.last {
                    let newLeft = Array(left.dropLast()), newSub = [stolen] + sub
                    children[idx - 1] = .branch(summarize(newLeft), newLeft)
                    children[idx] = .branch(summarize(newSub), newSub)
                }
            }
        default: break
        }
    }
}
