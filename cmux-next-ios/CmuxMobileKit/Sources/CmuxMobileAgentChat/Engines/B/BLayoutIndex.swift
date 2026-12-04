import CoreGraphics

/// Engine B's geometry, by hand: each row's gap and height in order, the tops they add up to, and the
/// searches the list makes on every frame (the rows in a band, the row under a y). Tops are summed
/// again only from the first row that changed, so a streamed token (the last row grows) costs one
/// addition, and a page of older turns landing above costs one pass.
///
/// Pure value work with no UIKit, so its anchor math is tested on its own (`EngineBLayoutTests`).
final class BLayoutIndex {
    private(set) var ids: [String] = []
    private var gaps: [CGFloat] = []
    private(set) var heights: [CGFloat] = []
    private var tops: [CGFloat] = []
    private var positions: [String: Int] = [:]
    private var dirtyFrom: Int? = 0
    private var total: CGFloat = 0

    /// Space under the last row.
    var trailingGap: CGFloat = 24 {
        didSet { if trailingGap != oldValue { markDirty(ids.count) } }
    }

    var count: Int { ids.count }

    /// The rows in order. A row keeps its place in the sums when it is the same at the same index.
    func reset(ids newIDs: [String], gaps newGaps: [CGFloat], heights newHeights: [CGFloat]) {
        precondition(newIDs.count == newGaps.count && newIDs.count == newHeights.count)
        var first: Int?
        let common = min(newIDs.count, ids.count)
        for row in 0..<common where newIDs[row] != ids[row] || newGaps[row] != gaps[row] || newHeights[row] != heights[row] {
            first = row
            break
        }
        if first == nil, newIDs.count != ids.count { first = common }
        guard let first else { return }
        var moved = newIDs.count != ids.count
        if !moved {
            for row in first..<newIDs.count where newIDs[row] != ids[row] {
                moved = true
                break
            }
        }
        ids = newIDs
        gaps = newGaps
        heights = newHeights
        if moved {
            positions = Dictionary(newIDs.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        }
        markDirty(first)
    }

    func row(of id: String) -> Int? { positions[id] }

    /// Sets one row's height; returns how much it changed.
    @discardableResult
    func setHeight(_ height: CGFloat, at row: Int) -> CGFloat {
        guard row < heights.count else { return 0 }
        let delta = height - heights[row]
        guard abs(delta) > 0.01 else { return 0 }
        heights[row] = height
        markDirty(row)
        return delta
    }

    func top(at row: Int) -> CGFloat {
        prepare()
        return row < tops.count ? tops[row] : total
    }

    func top(of id: String) -> CGFloat? {
        positions[id].map { top(at: $0) }
    }

    func height(at row: Int) -> CGFloat { row < heights.count ? heights[row] : 0 }

    func height(of id: String) -> CGFloat? { positions[id].map { heights[$0] } }

    /// The rows' total height, gaps and the trailing gap included (none when empty).
    var contentHeight: CGFloat {
        prepare()
        return total
    }

    /// The first row whose bottom is below `y` (`count` when none is).
    func firstRow(bottomAfter y: CGFloat) -> Int {
        prepare()
        var low = 0, high = ids.count
        while low < high {
            let mid = (low + high) / 2
            if tops[mid] + heights[mid] <= y { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// The rows any part of which lies between `minY` and `maxY`.
    func rows(from minY: CGFloat, to maxY: CGFloat) -> Range<Int> {
        let first = firstRow(bottomAfter: minY)
        var end = first
        while end < ids.count, tops[end] < maxY { end += 1 }
        return first..<end
    }

    /// What a reader at `y` (the top of what shows) is reading: the first row whose bottom is below
    /// it, and that row's top. After the rows change, moving the content by the change in that top
    /// keeps what they read where it was.
    func anchor(below y: CGFloat) -> BAnchor? {
        let row = firstRow(bottomAfter: y)
        guard row < ids.count else { return nil }
        return BAnchor(id: ids[row], top: tops[row])
    }

    /// `anchor(below:)` and the rows after it that start above `maxY`, top to bottom (rows in `moving`, which
    /// change place by design, left out while another is there): when the rows change,
    /// the first of them still there is the one kept in place. The first row can leave: `session-start`
    /// is the first turn's row, so an older page landing moves it into that page (held out until laid
    /// out), and with it gone the rows the reader was on must still hold still.
    func anchors(below y: CGFloat, through maxY: CGFloat, skipping moving: Set<String> = []) -> [BAnchor] {
        var row = firstRow(bottomAfter: y)
        var found: [BAnchor] = []
        while row < ids.count, found.isEmpty || tops[row] < maxY {
            if !moving.contains(ids[row]) || row + 1 == ids.count { found.append(BAnchor(id: ids[row], top: tops[row])) }
            row += 1
        }
        return found
    }

    /// The first of `anchors` still in the index, with how far its top moved.
    func shift(keeping anchors: [BAnchor]) -> CGFloat? {
        for anchor in anchors {
            if let top = top(of: anchor.id) { return top - anchor.top }
        }
        return nil
    }

    private func markDirty(_ row: Int) {
        dirtyFrom = min(dirtyFrom ?? row, row)
    }

    private func prepare() {
        guard let dirty = dirtyFrom else { return }
        dirtyFrom = nil
        if tops.count > ids.count { tops.removeSubrange(ids.count...) }
        let from = min(dirty, ids.count, tops.count)
        var y: CGFloat = from > 0 ? tops[from - 1] + heights[from - 1] : 0
        tops.reserveCapacity(ids.count)
        for row in from..<ids.count {
            y += gaps[row]
            if row < tops.count { tops[row] = y } else { tops.append(y) }
            y += heights[row]
        }
        total = ids.isEmpty ? 0 : y + trailingGap
    }
}

/// A row a reader is on and its top, in content coordinates (`BLayoutIndex.anchor(below:)`).
struct BAnchor: Equatable {
    var id: String
    var top: CGFloat
}
