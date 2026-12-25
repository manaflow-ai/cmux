import Foundation

/// Each shown row's index by id, kept through rows coming and going anywhere in O(rows edited + blocks): an id holds
/// a label, labels ascend in the rows' order, and a row's index is its label's rank (its block's first index plus its
/// place in the block). A plain dictionary of indices wrote every row after an edit (5000 for a fold of 10 at the
/// top). Built whole, the labels are the indices spaced `gap` apart, and an index is a division.
struct ListIDIndex {
    static let gap = 1 << 32
    static let blockSize = 64

    private var labels: [String: Int] = [:]
    /// Labels in the rows' order, in blocks.
    private var blocks: [[Int]] = []
    /// The index of each block's first row.
    private var starts: [Int] = []
    private(set) var count = 0
    /// No edit since the build: a label is its index times `gap`.
    private var uniform = true
    /// Ids written to or removed from the index since it began (`ListEngineCounters.rowsIndexed`).
    private(set) var writes = 0

    init() {}

    /// The ids of `items`, in order.
    init(_ items: [ListItem]) {
        labels.reserveCapacity(items.count)
        for (index, item) in items.enumerated() { labels[item.row.id] = index * Self.gap }
        count = items.count
        blocks = Self.blocks(count: count)
        restart(from: 0)
    }

    subscript(id: String) -> Int? {
        guard let label = labels[id] else { return nil }
        return rank(label)
    }

    func contains(_ id: String) -> Bool { labels[id] != nil }

    /// Takes the rows `ids` out, at `range`.
    mutating func remove(_ range: Range<Int>, ids: [String]) {
        guard !range.isEmpty else { return }
        for id in ids where labels.removeValue(forKey: id) != nil { writes += 1 }
        let (first, local) = locate(range.lowerBound)
        var block = first, from = local, left = range.count
        while left > 0 {
            let take = min(left, blocks[block].count - from)
            blocks[block].removeSubrange(from..<(from + take))
            left -= take
            if blocks[block].isEmpty { blocks.remove(at: block) } else { block += 1 }
            from = 0
        }
        count -= range.count
        uniform = false
        restart(from: first)
    }

    /// Puts `ids` in before row `index`. `order`: the rows after the edit (their ids, should the labels around the place
    /// have no room left between them).
    mutating func insert(_ ids: [String], at index: Int, order: [ListItem]) {
        guard !ids.isEmpty else { return }
        if count == 0 {
            self = ListIDIndex(order)
            return
        }
        let lower = index > 0 ? label(at: index - 1) : label(at: 0) - Self.gap * (ids.count + 1)
        let upper = index < count ? label(at: index) : label(at: count - 1) + Self.gap * (ids.count + 1)
        let step = (upper - lower) / (ids.count + 1)
        let (block, local) = index == count ? (blocks.count - 1, blocks[blocks.count - 1].count) : locate(index)
        let fresh = (0..<ids.count).map { lower + step * ($0 + 1) }
        blocks[block].insert(contentsOf: fresh, at: local)
        count += ids.count
        uniform = false
        if step >= 1 {
            for (id, label) in zip(ids, fresh) { labels[id] = label }
            writes += ids.count
        } else if !relabel(block, order: order) {
            // No room between the neighbours' labels, nor across the block's: every row is labelled again, as a build.
            let written = writes
            self = ListIDIndex(order)
            writes += written
            return
        }
        if blocks[block].count > 2 * Self.blockSize {
            let rows = blocks[block]
            var pieces: [[Int]] = []
            var start = 0
            while start < rows.count {
                let end = rows.count - start < 2 * Self.blockSize ? rows.count : start + Self.blockSize
                pieces.append(Array(rows[start..<end]))
                start = end
            }
            blocks.replaceSubrange(block...block, with: pieces)
        }
        restart(from: block)
    }

    // MARK: Labels

    private func label(at index: Int) -> Int {
        let (block, local) = locate(index)
        return blocks[block][local]
    }

    private func rank(_ label: Int) -> Int {
        if uniform { return label / Self.gap }
        // The first block whose last label is at or past it, then the label's place in that block.
        var low = 0, high = blocks.count - 1
        while low < high {
            let mid = (low + high) / 2
            if blocks[mid][blocks[mid].count - 1] < label { low = mid + 1 } else { high = mid }
        }
        let labels = blocks[low]
        var first = 0, last = labels.count - 1
        while first < last {
            let mid = (first + last) / 2
            if labels[mid] < label { first = mid + 1 } else { last = mid }
        }
        return starts[low] + first
    }

    private func locate(_ index: Int) -> (block: Int, local: Int) {
        let guess = index / Self.blockSize
        if guess < starts.count, starts[guess] == guess * Self.blockSize, index - starts[guess] < blocks[guess].count {
            return (guess, index - starts[guess])
        }
        var low = 0, high = starts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= index { low = mid } else { high = mid - 1 }
        }
        return (low, index - starts[low])
    }

    private mutating func restart(from block: Int) {
        let from = min(block, starts.count)
        starts.removeSubrange(from...)
        var start = from == 0 ? 0 : starts[from - 1] + blocks[from - 1].count
        for b in from..<blocks.count {
            starts.append(start)
            start += blocks[b].count
        }
    }

    /// Labels the rows of `block` again (the rows `order` has there), evenly across the room between the blocks
    /// either side. False, with nothing written, when there is too little room.
    private mutating func relabel(_ block: Int, order: [ListItem]) -> Bool {
        let rows = blocks[block].count
        let span = Self.gap * (rows + 1)
        let before = block > 0 ? blocks[block - 1][blocks[block - 1].count - 1] : nil
        let after = block + 1 < blocks.count ? blocks[block + 1][0] : nil
        let lower = before ?? (after.map { $0 - span } ?? 0)
        let upper = after ?? lower + span
        let step = (upper - lower) / (rows + 1)
        guard step >= 1 else { return false }
        let start = starts[block]
        for local in 0..<rows {
            let label = lower + step * (local + 1)
            blocks[block][local] = label
            labels[order[start + local].row.id] = label
        }
        writes += rows
        return true
    }

    private static func blocks(count: Int) -> [[Int]] {
        var blocks: [[Int]] = []
        blocks.reserveCapacity(count / blockSize + 1)
        var start = 0
        while start < count {
            let end = min(count, start + blockSize)
            blocks.append((start..<end).map { $0 * gap })
            start = end
        }
        return blocks
    }
}
