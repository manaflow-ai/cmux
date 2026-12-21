// Source: CmuxMetalTranscript/Sources/CmuxMetalTranscriptCore/HeightIndex.swift (feat-cmux-next-metal-transcript), renamed ListHeightIndex; dedupe into one shared package later.
import Foundation

/// Prefix sums of row heights (a Fenwick tree): the top of any block, the block at any offset, and a height
/// change, each in O(log n). This is what makes a million-block transcript virtual: nothing walks the blocks above
/// the viewport.
public struct ListHeightIndex: Sendable {
    private var tree: [Double] = [0]
    private(set) var heights: [Double] = []
    public private(set) var total: Double = 0

    public init() {}

    public init(heights: [Double]) {
        rebuild(heights)
    }

    public var count: Int { heights.count }

    public func height(_ index: Int) -> Double { heights[index] }

    /// O(n): every block's height at once (a new width, a new document).
    public mutating func rebuild(_ newHeights: [Double]) {
        heights = newHeights
        tree = [Double](repeating: 0, count: newHeights.count + 1)
        var sum = 0.0
        for i in 0..<newHeights.count {
            sum += newHeights[i]
            tree[i + 1] += newHeights[i]
            let parent = (i + 1) + ((i + 1) & -(i + 1))
            if parent <= newHeights.count { tree[parent] += tree[i + 1] }
        }
        total = sum
    }

    public mutating func append(_ height: Double) {
        heights.append(height)
        let n = heights.count
        // tree[n] covers (n - lowbit(n), n]: sum it from the blocks already there.
        var value = height
        var child = n - 1
        let low = n - (n & -n)
        while child > low {
            value += tree[child]
            child -= child & -child
        }
        tree.append(value)
        total += height
    }

    public mutating func removeLast(_ count: Int) {
        guard count > 0 else { return }
        let keep = heights.count - count
        for i in keep..<heights.count { total -= heights[i] }
        heights.removeLast(count)
        tree.removeLast(count)
        if heights.isEmpty { total = 0 }
    }

    /// Returns the change in total height.
    @discardableResult
    public mutating func set(_ index: Int, _ height: Double) -> Double {
        let delta = height - heights[index]
        guard delta != 0 else { return 0 }
        heights[index] = height
        total += delta
        var i = index + 1
        while i < tree.count {
            tree[i] += delta
            i += i & -i
        }
        return delta
    }

    /// The sum of the heights of the blocks before `index`: the block's top.
    public func top(_ index: Int) -> Double {
        var sum = 0.0
        var i = min(index, heights.count)
        while i > 0 {
            sum += tree[i]
            i -= i & -i
        }
        return sum
    }

    /// The block holding `offset` (the last block when `offset` is past the end), and the offset's distance below
    /// that block's top.
    public func block(at offset: Double) -> (index: Int, within: Double) {
        guard !heights.isEmpty else { return (0, 0) }
        if offset <= 0 { return (0, offset) }
        var position = 0
        var remaining = offset
        var step = 1
        while step * 2 <= heights.count { step *= 2 }
        while step > 0 {
            let next = position + step
            if next <= heights.count, tree[next] <= remaining {
                position = next
                remaining -= tree[next]
            }
            step /= 2
        }
        if position >= heights.count { return (heights.count - 1, remaining + heights[heights.count - 1]) }
        return (position, remaining)
    }
}
