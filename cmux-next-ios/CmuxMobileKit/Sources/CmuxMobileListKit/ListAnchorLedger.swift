import CoreGraphics

/// The anchor ledger (cmux-next-ios/docs/infinite-lists.md, rule 3): whether the row being read moved
/// on screen without a scroll. Between two samples it holds how far the offset moved for reasons the
/// reader sees as scrolling (explained), and the corrections UIKit still owes for rows above the reader
/// that changed height (pending), so the offset move that pays one is not taken for the person's
/// scroll. A list's frame-shift measure is `moved + explained`, where `moved` is how far the reader's
/// row moved on screen: anything past 0.5 pt is a shift no scroll explains. Plain values, so the rules
/// are tested without UIKit.
public struct ListAnchorLedger: Sendable {
    /// Offset moves since the last sample that the scroll explains.
    public private(set) var explained: CGFloat = 0
    /// Corrections the layout or UIKit asked for and has yet to apply.
    public private(set) var pending: CGFloat = 0
    /// The corrections owed for rows that sized above the reader, by row: the layout may ask for
    /// the same one again (`corrected`), which is owed once.
    private var owed: [Int: CGFloat] = [:]
    /// The corrections paid since the last layout pass: the offset moved, the visible cells move
    /// in the next pass. Not an interval's: a sample does not clear it.
    private var unlaid: CGFloat = 0

    /// An empty ledger.
    public init() {}

    /// An offset move the scroll explains: the finger, a fling, the list's own deliberate move.
    public mutating func explain(_ delta: CGFloat) {
        explained += delta
    }

    /// The layout asked to move the offset by `delta` to keep the rows below a row that changed
    /// height (`item`) where they were.
    public mutating func corrected(_ delta: CGFloat, item: Int?) {
        if let item, let sized = owed.removeValue(forKey: item) {
            pending += delta - sized
        } else {
            pending += delta
        }
    }

    /// A row's cell sized itself `delta` taller (or shorter) than the layout had it; `aboveReader`
    /// when the row starts above the reader's top edge. Such a row moves everything the reader sees,
    /// and the offset follows it to keep them in place: UIKit does that itself for a cell it sizes
    /// outside a layout pass (one it prepares ahead of the scroll), with no layout correction to
    /// announce it, from a set of the offset that looks like the scroll's own.
    public mutating func sized(item: Int, by delta: CGFloat, aboveReader: Bool) {
        guard aboveReader else { return }
        owed[item, default: 0] += delta
        pending += delta
    }

    /// Whether an offset move of `delta` pays a pending correction (UIKit may pay several rows'
    /// corrections one at a time or together); takes it from what is pending when it does.
    public mutating func pays(_ delta: CGFloat) -> Bool {
        guard pending != 0, delta * pending > 0, abs(delta) <= abs(pending) + 0.5 else { return false }
        pending = abs(pending - delta) < 0.5 ? 0 : pending - delta
        unlaid += delta
        return true
    }

    /// A correction UIKit already applied where the measure does not see it as paid (in its own work
    /// after a layout pass, inside the layer's layout): no longer pending, so no later offset move
    /// pays it. Like `pays`, never past what is pending, and only a move the same way.
    public mutating func settle(_ delta: CGFloat) {
        guard pending != 0, delta * pending > 0 else { return }
        pending = abs(delta) >= abs(pending) - 0.5 ? 0 : pending - delta
    }

    /// The offset the visible cells were last laid out against, from the offset now: a layout pass
    /// that keeps the reader in place holds them against it. Each pass takes it once.
    public mutating func takeDrawnOffset(_ offset: CGFloat) -> CGFloat {
        defer { unlaid = 0 }
        return offset - unlaid
    }

    /// The interval ended (a layout pass, or an update, as the list leaves it): the next one starts
    /// empty. The list ends it at the same points whether or not a probe samples it.
    public mutating func reset() {
        explained = 0
        pending = 0
        owed.removeAll(keepingCapacity: true)
    }

    // MARK: Which row anchors

    /// The positions in the anchor (top to bottom on screen, or lowest first for an anchor read from
    /// the bottom), in the order a restore after an update tries them: the first still in the list
    /// and in its place is put back where it was on screen.
    ///
    /// `reading` is the row being read when the list was last laid out (the frame the reader saw): it
    /// comes first, then the rows after it, then those before it, nearest first. A fling carries that
    /// row a few points past the top edge between the frame that drew it and an update landing; it is
    /// still the row the reader was looking at, and the one the frame-shift measure follows. Passing it
    /// over as a row cut by the top edge kept the row under it still instead, so rows inserted right
    /// under it moved it by their own height (stress run 46535783801: `@a1,U-83.0,r'+132.7`, 106 pt).
    ///
    /// Without it, every row in order, less the first when it is cut by the top edge (`straddles`): a
    /// cut row that changes height then keeps the rows below it still (1fe6e275).
    public static func candidates(count: Int, reading: Int?, straddles: Bool) -> [Int] {
        guard count > 0 else { return [] }
        if let reading, reading >= 0, reading < count {
            return Array(reading ..< count) + Array((0 ..< reading).reversed())
        }
        return Array((straddles && count > 1 ? 1 : 0) ..< count)
    }

    /// Whether a row kept its place among its neighbours across an update: the distance in rows to a
    /// neighbour (`oldGap` before, `newGap` after) kept its sign and changed by at most
    /// `max(2, |oldGap|)` (rows inserted or removed between them), so the row was not moved to another
    /// part of the list (to the newest end, re-sorted). The restore keeps only such a row, and the
    /// frame-shift measure follows only such a row: one rule, so the measure judges the row the restore
    /// kept, also when a row lands right under it.
    public static func keptItsPlace(oldGap: Int, newGap: Int) -> Bool {
        oldGap.signum() == newGap.signum() && abs(newGap - oldGap) <= max(2, abs(oldGap))
    }
}
