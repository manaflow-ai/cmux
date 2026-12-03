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
    /// Rows whose correction an offset move paid as one whole row's (``pays(_:exactly:)``): a later
    /// move of the same size does not pay it again.
    private var paidRows: Set<Int> = []
    /// Each row's whole correction this interval, as sized or as the layout announced it: what one
    /// offset set that pays a single row moves by (``pays(_:exactly:)``). Kept after `corrected`
    /// drops the row from `owed`.
    private var wholes: [Int: CGFloat] = [:]

    /// Whether row `item` sized as a row above the reader this interval (or the layout corrected for
    /// it): the rows below it stay put, so a hold must not keep its own top.
    func sizedAbove(_ item: Int) -> Bool { wholes[item] != nil }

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
        if let item { wholes[item] = delta }
    }

    /// A row's cell sized itself `delta` taller (or shorter) than the layout had it; `aboveReader`
    /// when the row starts above the reader's top edge. Such a row moves everything the reader sees,
    /// and the offset follows it to keep them in place: UIKit does that itself for a cell it sizes
    /// outside a layout pass (one it prepares ahead of the scroll), with no layout correction to
    /// announce it, from a set of the offset that looks like the scroll's own.
    mutating func sized(item: Int, by delta: CGFloat, aboveReader: Bool) {
        guard aboveReader else { return }
        owed[item, default: 0] += delta
        wholes[item, default: 0] += delta
        pending += delta
    }

    /// Whether an offset move of `delta` pays a pending correction (UIKit may pay several rows'
    /// corrections one at a time or together); takes it from what is pending when it does.
    /// `exactly`: the move is a set of the offset the scroll made (a finger's or a fling's step, which
    /// UIKit's own correction can look like), which pays only a whole correction: all that is pending,
    /// or one row's. A step smaller than what is pending, the same way, taken for a part of it, was
    /// never explained, and the next pass undid it (a fling that stalled a frame).
    mutating func pays(_ delta: CGFloat, exactly: Bool = false) -> Bool {
        guard pending != 0, delta * pending > 0, abs(delta) <= abs(pending) + 0.5 else { return false }
        if exactly, abs(delta - pending) >= 0.5 {
            guard let row = wholes.first(where: { !paidRows.contains($0.key) && abs(delta - $0.value) < 0.5 })?.key else { return false }
            paidRows.insert(row)
        }
        pending = abs(pending - delta) < 0.5 ? 0 : pending - delta
        return true
    }

    /// A correction UIKit already applied where the measure does not see it as paid (in its own work
    /// after a layout pass, inside the layer's layout): no longer pending, so no later offset move
    /// pays it. Like `pays`, never past what is pending, and only a move the same way.
    mutating func settle(_ delta: CGFloat) {
        guard pending != 0, delta * pending > 0 else { return }
        pending = abs(delta) >= abs(pending) - 0.5 ? 0 : pending - delta
    }

    /// The interval ended (a layout pass, or an update, as the list leaves it): the next one starts
    /// empty. The list ends it at the same points whether or not a probe samples it.
    mutating func reset() {
        explained = 0
        pending = 0
        owed.removeAll(keepingCapacity: true)
        paidRows.removeAll(keepingCapacity: true)
        wholes.removeAll(keepingCapacity: true)
    }
}
