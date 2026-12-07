public import CoreGraphics

/// A ``SidebarLayout``'s rows, sorted by y, with each row's y read from a prefix sum (RFD 0226 section 5, item 1:
/// "Positions come from a prefix-sum structure, not a linear offset walk").
///
/// The rows are kept in chunks of `chunkSize`, each its own copy-on-write buffer, and a Fenwick tree holds how far
/// each chunk's rows moved since they were stored: a row's y is its stored y plus the prefix sum of the moves up to
/// its chunk. A row whose height changes (`SidebarLayout.resizeRow`) moves the rest of its chunk and adds one move
/// to the tree: O(chunk + log rows), where a flat array rewrote every later row's y. And a change to a copy of a
/// shown layout (the list keeps `displayed` while it splices onto a copy) copies the one chunk it writes plus the
/// chunk table (one reference per `chunkSize` rows), where a flat array copied every row first.
///
/// Reading a row costs one prefix sum (about log2(rows / chunkSize) adds); a walk in order (`makeIterator`) sums
/// once per chunk.
public nonisolated struct SidebarLayoutRows: RandomAccessCollection, Hashable, Sendable {
    public typealias Index = Int
    public typealias Indices = Range<Int>

    /// Rows per chunk: a height change rewrites at most this many rows' y.
    static let chunkSize = 64

    /// The rows, `chunkSize` to a chunk (the last one may hold fewer); each row's y without its chunk's move.
    private var chunks: [[SidebarRow]]
    /// Fenwick tree (1-based, one slot per chunk) of the moves: chunk `c`'s rows sit `move(ofChunk: c)` lower.
    private var tree: [CGFloat]
    public private(set) var count: Int

    public init() {
        chunks = []
        tree = [0]
        count = 0
    }

    public init<S: Sequence>(_ rows: S) where S.Element == SidebarRow {
        var chunks: [[SidebarRow]] = []
        var chunk: [SidebarRow] = []
        chunk.reserveCapacity(Self.chunkSize)
        var count = 0
        for row in rows {
            chunk.append(row)
            count += 1
            if chunk.count == Self.chunkSize {
                chunks.append(chunk)
                chunk = []
                chunk.reserveCapacity(Self.chunkSize)
            }
        }
        if !chunk.isEmpty { chunks.append(chunk) }
        self.chunks = chunks
        self.tree = Array(repeating: 0, count: chunks.count + 1)
        self.count = count
    }

    public var startIndex: Int { 0 }
    public var endIndex: Int { count }
    public var indices: Range<Int> { 0..<count }
    public func index(after i: Int) -> Int { i + 1 }
    public func index(before i: Int) -> Int { i - 1 }

    public subscript(position: Int) -> SidebarRow {
        let c = position / Self.chunkSize
        var row = chunks[c][position - c * Self.chunkSize]
        row.y += move(ofChunk: c)
        return row
    }

    /// How far chunk `c`'s rows sit below their stored y: the tree's prefix sum up to `c`.
    private func move(ofChunk c: Int) -> CGFloat {
        var sum: CGFloat = 0
        var i = c + 1
        while i > 0 {
            sum += tree[i]
            i &= i - 1
        }
        return sum
    }

    /// Moves every row of chunk `c` and after by `dy`: one tree update, no row written.
    private mutating func moveChunks(from c: Int, by dy: CGFloat) {
        var i = c + 1
        while i < tree.count {
            tree[i] += dy
            i += i & -i
        }
    }

    /// Moves the y of the rows from `start` to the end by `dy` (a fold, a height change): the rest of `start`'s chunk
    /// in place, the chunks after it in one tree update.
    mutating func moveY(from start: Int, by dy: CGFloat) {
        guard dy != 0, start < count else { return }
        let c = start / Self.chunkSize
        let first = start - c * Self.chunkSize
        if first == 0 { return moveChunks(from: c, by: dy) }
        for k in first..<chunks[c].count { chunks[c][k].y += dy }
        moveChunks(from: c + 1, by: dy)
    }

    /// Changes the row at `position` in place; its stored y moves only if `change` moved it.
    mutating func update(at position: Int, _ change: (inout SidebarRow) -> Void) {
        let c = position / Self.chunkSize, k = position - c * Self.chunkSize
        let shift = move(ofChunk: c)
        let stored = chunks[c][k].y
        var row = chunks[c][k]
        row.y = stored + shift
        change(&row)
        row.y = row.y == stored + shift ? stored : row.y - shift
        chunks[c][k] = row
    }

    /// Replaces the rows in `range` with `new`. As many rows as it replaces: each written in place. Otherwise the rows
    /// are chunked again (a fold, an insert: O(rows), as an array's splice).
    mutating func replaceSubrange(_ range: Range<Int>, with new: [SidebarRow]) {
        if range.count == new.count {
            for (offset, row) in new.enumerated() { update(at: range.lowerBound + offset) { $0 = row } }
            return
        }
        var rows = Array(self[..<range.lowerBound])
        rows.reserveCapacity(count - range.count + new.count)
        rows.append(contentsOf: new)
        rows.append(contentsOf: self[range.upperBound...])
        self = SidebarLayoutRows(rows)
    }

    /// Walks the rows in order, one prefix sum per chunk.
    public struct Iterator: IteratorProtocol {
        fileprivate let rows: SidebarLayoutRows
        fileprivate var position = 0
        fileprivate var chunk = -1
        fileprivate var move: CGFloat = 0

        public mutating func next() -> SidebarRow? {
            guard position < rows.count else { return nil }
            let c = position / SidebarLayoutRows.chunkSize
            if c != chunk {
                chunk = c
                move = rows.move(ofChunk: c)
            }
            var row = rows.chunks[c][position - c * SidebarLayoutRows.chunkSize]
            row.y += move
            position += 1
            return row
        }
    }

    public func makeIterator() -> Iterator { Iterator(rows: self) }

    public static func == (lhs: SidebarLayoutRows, rhs: SidebarLayoutRows) -> Bool {
        guard lhs.count == rhs.count else { return false }
        if lhs.tree == rhs.tree { return lhs.chunks == rhs.chunks }
        return lhs.elementsEqual(rhs)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(count)
        for row in self { hasher.combine(row) }
    }
}
