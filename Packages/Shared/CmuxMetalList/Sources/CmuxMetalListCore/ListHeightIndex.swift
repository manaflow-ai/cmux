// Source: CmuxMetalTranscript/Sources/CmuxMetalTranscriptCore/HeightIndex.swift (feat-cmux-next-metal-transcript), renamed
// ListHeightIndex and made of blocks, so rows can come and go in the middle; dedupe into one shared package later.
import Foundation

/// Row heights in blocks of about `blockSize`, with prefix sums of the blocks' heights (a Fenwick tree over the
/// blocks): the top of any row, the row at any offset and a height change in O(log blocks + block size), and rows
/// put in or taken out anywhere in O(rows edited + blocks), without reading the other rows. A flat Fenwick tree
/// over the rows had to be built again for an edit in the middle: 5000 heights for a fold of 10.
public struct ListHeightIndex: Sendable {
    /// Rows a new block holds; a block that grows past twice that splits.
    static let blockSize = 64

    private var blocks: [[Double]] = []
    /// The index of each block's first row.
    private var starts: [Int] = []
    /// Each block's height, summed in its order.
    private var sums: [Double] = []
    /// A Fenwick tree over `sums`.
    private var tree: [Double] = [0]
    public private(set) var count = 0
    public private(set) var total: Double = 0

    public init() {}

    public init(heights: [Double]) {
        rebuild(heights)
    }

    public func height(_ index: Int) -> Double {
        let (block, local) = locate(index)
        return blocks[block][local]
    }

    /// O(n): every row's height at once (a new width, a new document).
    public mutating func rebuild(_ newHeights: [Double]) {
        blocks = []
        blocks.reserveCapacity(newHeights.count / Self.blockSize + 1)
        var start = 0
        while start < newHeights.count {
            let end = min(newHeights.count, start + Self.blockSize)
            blocks.append(Array(newHeights[start..<end]))
            start = end
        }
        count = newHeights.count
        sums = blocks.map { $0.reduce(0, +) }
        restructure(from: 0)
    }

    public mutating func append(_ height: Double) {
        insert([height], at: count)
    }

    public mutating func removeLast(_ count: Int) {
        guard count > 0 else { return }
        remove(self.count - count..<self.count)
    }

    /// Returns the change in total height.
    @discardableResult
    public mutating func set(_ index: Int, _ height: Double) -> Double {
        let (block, local) = locate(index)
        let delta = height - blocks[block][local]
        guard delta != 0 else { return 0 }
        blocks[block][local] = height
        let sum = blocks[block].reduce(0, +)
        let change = sum - sums[block]
        sums[block] = sum
        var i = block + 1
        while i < tree.count {
            tree[i] += change
            i += i & -i
        }
        total = prefix(blocks.count)
        return delta
    }

    /// Puts `heights` in before row `index` (`count`: after the last). O(heights + blocks).
    public mutating func insert(_ heights: [Double], at index: Int) {
        guard !heights.isEmpty else { return }
        precondition(index >= 0 && index <= count, "ListHeightIndex.insert: \(index) outside 0...\(count)")
        if blocks.isEmpty {
            rebuild(heights)
            return
        }
        let (block, local) = index == count ? (blocks.count - 1, blocks[blocks.count - 1].count) : locate(index)
        blocks[block].insert(contentsOf: heights, at: local)
        sums[block] = blocks[block].reduce(0, +)
        count += heights.count
        if blocks[block].count > 2 * Self.blockSize {
            // Split into blocks of `blockSize`, the last one taking the rest.
            let rows = blocks[block]
            var pieces: [[Double]] = []
            var start = 0
            while start < rows.count {
                let end = rows.count - start < 2 * Self.blockSize ? rows.count : start + Self.blockSize
                pieces.append(Array(rows[start..<end]))
                start = end
            }
            blocks.replaceSubrange(block...block, with: pieces)
            sums.replaceSubrange(block...block, with: pieces.map { $0.reduce(0, +) })
        }
        restructure(from: block)
    }

    /// Takes the rows of `range` out. O(rows taken + blocks).
    public mutating func remove(_ range: Range<Int>) {
        guard !range.isEmpty else { return }
        precondition(range.lowerBound >= 0 && range.upperBound <= count, "ListHeightIndex.remove: \(range) outside 0..<\(count)")
        let (first, local) = locate(range.lowerBound)
        var block = first, from = local, left = range.count
        while left > 0 {
            let take = min(left, blocks[block].count - from)
            blocks[block].removeSubrange(from..<(from + take))
            left -= take
            if blocks[block].isEmpty {
                blocks.remove(at: block)
                sums.remove(at: block)
            } else {
                sums[block] = blocks[block].reduce(0, +)
                block += 1
            }
            from = 0
        }
        count -= range.count
        restructure(from: first)
    }

    /// The sum of the heights of the rows before `index`: the row's top.
    public func top(_ index: Int) -> Double {
        guard index < count else { return index <= 0 ? 0 : prefix(blocks.count) }
        guard index > 0 else { return 0 }
        let (block, local) = locate(index)
        var sum = prefix(block)
        let rows = blocks[block]
        for i in 0..<local { sum += rows[i] }
        return sum
    }

    /// The row holding `offset` (the last row when `offset` is past the end), and the offset's distance below that
    /// row's top: the last row whose top is at or above `offset`.
    public func block(at offset: Double) -> (index: Int, within: Double) {
        guard count > 0 else { return (0, 0) }
        if offset <= 0 { return (0, offset) }
        // The last block whose top is at or above the offset.
        var position = 0
        var remaining = offset
        var step = 1
        while step * 2 <= blocks.count { step *= 2 }
        while step > 0 {
            let next = position + step
            if next <= blocks.count, tree[next] <= remaining {
                position = next
                remaining -= tree[next]
            }
            step /= 2
        }
        // Then row by row, on into the next blocks when the sums' rounding left it at a block's end.
        var block = min(position, blocks.count - 1)
        if position >= blocks.count { remaining += sums[block] }
        var local = 0
        var index = starts[block]
        while true {
            let rows = blocks[block]
            while local < rows.count, rows[local] <= remaining {
                remaining -= rows[local]
                local += 1
                index += 1
            }
            if local < rows.count || block == blocks.count - 1 { break }
            block += 1
            local = 0
        }
        if index >= count { return (count - 1, remaining + height(count - 1)) }
        return (index, remaining)
    }

    // MARK: Blocks

    /// The block holding row `index` and the row's place in it.
    private func locate(_ index: Int) -> (block: Int, local: Int) {
        precondition(index >= 0 && index < count, "ListHeightIndex: row \(index) outside 0..<\(count)")
        // Every block full (no edit since a rebuild): a division.
        let guess = index / Self.blockSize
        if guess < starts.count, starts[guess] == guess * Self.blockSize,
           index - starts[guess] < blocks[guess].count {
            return (guess, index - starts[guess])
        }
        var low = 0, high = starts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= index { low = mid } else { high = mid - 1 }
        }
        return (low, index - starts[low])
    }

    /// The heights of the blocks before `block`.
    private func prefix(_ block: Int) -> Double {
        var sum = 0.0
        var i = min(block, blocks.count)
        while i > 0 {
            sum += tree[i]
            i -= i & -i
        }
        return sum
    }

    /// Starts from `block` on, and the tree, after blocks changed there (`sums` already holds the blocks' sums).
    private mutating func restructure(from block: Int) {
        let from = min(block, starts.count)
        starts.removeSubrange(from...)
        var start = from == 0 ? 0 : starts[from - 1] + blocks[from - 1].count
        for b in from..<blocks.count {
            starts.append(start)
            start += blocks[b].count
        }
        tree = [Double](repeating: 0, count: blocks.count + 1)
        for i in 0..<blocks.count {
            tree[i + 1] += sums[i]
            let parent = (i + 1) + ((i + 1) & -(i + 1))
            if parent <= blocks.count { tree[parent] += tree[i + 1] }
        }
        total = prefix(blocks.count)
    }
}
