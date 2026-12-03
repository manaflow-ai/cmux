import CoreGraphics

/// The frame-shift measure's account between two samples (``PagedListProbe/frameShift``): how far
/// the offset moved for reasons the reader sees as scrolling (explained), and the corrections UIKit
/// still owes for rows above the reader that changed height (pending), so the offset move that pays
/// one is not taken for the person's scroll. Plain values, so the rules are tested without UIKit.
struct PagedListShiftLedger {
    /// Offset moves since the last sample that the scroll explains.
    private(set) var explained: CGFloat = 0
    /// Corrections the layout or UIKit asked for and has yet to apply.
    private(set) var pending: CGFloat = 0
    /// The corrections owed for rows that sized above the reader, by row: the layout may ask for
    /// the same one again (`corrected`), which is owed once.
    private var owed: [Int: CGFloat] = [:]
    /// Rows whose correction is still owed (tests).
    var owedRows: Int { owed.count }
    /// Each row's correction still unpaid this interval, as sized or as the layout announced it: an
    /// offset set the scroll made pays one row's, or several rows' together (``pays(_:exactly:)``).
    /// Kept after `corrected` drops the row from `owed`.
    private var unpaid: [Int: CGFloat] = [:]
    /// Rows that sized as rows above the reader this interval, or that the layout corrected for.
    private var above: Set<Int> = []

    /// Whether row `item` sized as a row above the reader this interval (or the layout corrected for
    /// it): the rows below it stay put, so a hold must not keep its own top.
    func sizedAbove(_ item: Int) -> Bool { above.contains(item) }

    /// An offset move the scroll explains: the finger, a fling, the list's own deliberate move.
    mutating func explain(_ delta: CGFloat) {
        explained += delta
    }

    /// The layout asked to move the offset by `delta` to keep the rows below a row that changed
    /// height (`item`) where they were.
    mutating func corrected(_ delta: CGFloat, item: Int?) {
        if let item, let sized = owed.removeValue(forKey: item) {
            pending += delta - sized
        } else {
            pending += delta
        }
        if let item {
            unpaid[item] = delta
            above.insert(item)
        }
    }

    /// A row's cell sized itself `delta` taller (or shorter) than the layout had it; `aboveReader`
    /// when the row starts above the reader's top edge. Such a row moves everything the reader sees,
    /// and the offset follows it to keep them in place: UIKit does that itself for a cell it sizes
    /// outside a layout pass (one it prepares ahead of the scroll), with no layout correction to
    /// announce it, from a set of the offset that looks like the scroll's own.
    mutating func sized(item: Int, by delta: CGFloat, aboveReader: Bool) {
        guard aboveReader else { return }
        owed[item, default: 0] += delta
        unpaid[item, default: 0] += delta
        above.insert(item)
        pending += delta
    }

    /// Whether an offset move of `delta` pays a pending correction (UIKit may pay several rows'
    /// corrections one at a time or together); takes it from what is pending when it does.
    /// `exactly`: the move is a set of the offset the scroll made (a finger's or a fling's step, which
    /// UIKit's own correction can look like), which pays only whole corrections: all that is pending,
    /// or the unpaid corrections of some rows together (UIKit may pay some rows' and leave an earlier
    /// one owed). A step smaller than what is pending, the same way, taken for a part of it, was never
    /// explained, and the next pass undid it (a fling that stalled a frame).
    mutating func pays(_ delta: CGFloat, exactly: Bool = false) -> Bool {
        guard pending != 0, delta * pending > 0, abs(delta) <= abs(pending) + 0.5 else { return false }
        if exactly, abs(delta - pending) >= 0.5 {
            guard let rows = Self.rows(summingTo: delta, in: unpaid) else { return false }
            for row in rows { unpaid.removeValue(forKey: row) }
        } else if abs(delta - pending) < 0.5 {
            unpaid.removeAll(keepingCapacity: true)
        } else if let rows = Self.rows(summingTo: delta, in: unpaid) {
            for row in rows { unpaid.removeValue(forKey: row) }
        }
        pending = abs(pending - delta) < 0.5 ? 0 : pending - delta
        return true
    }

    /// Rows whose unpaid corrections sum to `delta` (within half a point): the fewest rows first. Only
    /// the rows of one interval, a handful; past 12 none is matched.
    static func rows(summingTo delta: CGFloat, in unpaid: [Int: CGFloat]) -> [Int]? {
        let rows = unpaid.filter { $0.value * delta > 0 }.sorted { $0.key < $1.key }
        guard !rows.isEmpty, rows.count <= 12 else { return nil }
        var best: [Int]?
        for mask in 1 ..< (1 << rows.count) {
            var sum: CGFloat = 0
            var picked: [Int] = []
            for (bit, row) in rows.enumerated() where mask & (1 << bit) != 0 {
                sum += row.value
                picked.append(row.key)
            }
            if abs(sum - delta) < 0.5, picked.count < (best?.count ?? .max) { best = picked }
        }
        return best
    }

    /// A correction UIKit already applied where the measure does not see it as paid (in its own work
    /// after a layout pass, inside the layer's layout): no longer pending, so no later offset move
    /// pays it. Like `pays`, never past what is pending, and only a move the same way.
    mutating func settle(_ delta: CGFloat) {
        guard pending != 0, delta * pending > 0 else { return }
        pending = abs(delta) >= abs(pending) - 0.5 ? 0 : pending - delta
        // The rows it settled are paid: a later set of the same size is the scroll's.
        if pending == 0 {
            unpaid.removeAll(keepingCapacity: true)
        } else if let rows = Self.rows(summingTo: delta, in: unpaid) {
            for row in rows { unpaid.removeValue(forKey: row) }
        }
    }

    /// The interval ended (a layout pass, or an update, as the list leaves it): the next one starts
    /// empty. The list ends it at the same points whether or not a probe samples it.
    mutating func reset() {
        explained = 0
        pending = 0
        owed.removeAll(keepingCapacity: true)
        unpaid.removeAll(keepingCapacity: true)
        above.removeAll(keepingCapacity: true)
    }
}
