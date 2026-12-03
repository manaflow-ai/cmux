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
    /// The corrections paid since the last layout pass: the offset moved, the visible cells move
    /// in the next pass. Not an interval's: a sample does not clear it.
    private var unlaid: CGFloat = 0
    /// Offset moves in this interval that no one explains yet but may turn out to be the reader's
    /// (outside pushes against the list's slide, before enough of them make a run).
    private var held: CGFloat = 0

    /// An offset move the scroll explains: the finger, a fling, the list's own deliberate move.
    mutating func explain(_ delta: CGFloat) {
        explained += delta
    }

    /// An offset move no one explains yet, which a later move in the same interval may show was the
    /// reader's (``explainHeld()``).
    mutating func hold(_ delta: CGFloat) {
        held += delta
    }

    /// The moves held in this interval were the reader's: the scroll explains them. Moves held in an
    /// interval already sampled were measured as shifts then and are not explained again.
    mutating func explainHeld() {
        explained += held
        held = 0
    }

    /// The moves held were no one's after all (the run they began broke): they stay unexplained.
    mutating func dropHeld() {
        held = 0
    }

    /// The layout asked to move the offset by `delta` to keep the rows below a row that changed
    /// height (`item`) where they were.
    mutating func corrected(_ delta: CGFloat, item: Int?) {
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
    mutating func sized(item: Int, by delta: CGFloat, aboveReader: Bool) {
        guard aboveReader else { return }
        owed[item, default: 0] += delta
        pending += delta
    }

    /// Whether an offset move of `delta` pays a pending correction (UIKit may pay several rows'
    /// corrections one at a time or together); takes it from what is pending when it does.
    mutating func pays(_ delta: CGFloat) -> Bool {
        guard pending != 0, delta * pending > 0, abs(delta) <= abs(pending) + 0.5 else { return false }
        pending = abs(pending - delta) < 0.5 ? 0 : pending - delta
        unlaid += delta
        return true
    }

    /// A correction UIKit already applied where the measure does not see it as paid (in its own work
    /// after a layout pass, inside the layer's layout): no longer pending, so no later offset move
    /// pays it. Like `pays`, never past what is pending, and only a move the same way.
    mutating func settle(_ delta: CGFloat) {
        guard pending != 0, delta * pending > 0 else { return }
        pending = abs(delta) >= abs(pending) - 0.5 ? 0 : pending - delta
    }

    /// The offset the visible cells were last laid out against, from the offset now: a layout pass
    /// that keeps the reader in place holds them against it. Each pass takes it once.
    mutating func takeDrawnOffset(_ offset: CGFloat) -> CGFloat {
        defer { unlaid = 0 }
        return offset - unlaid
    }

    /// The corrections owed end here as they do at every pass (they decide what a move is: `pays`),
    /// while the measure's account (`explained`, `held`) stays open for a sample that waits.
    mutating func closeCorrections() {
        pending = 0
        owed.removeAll(keepingCapacity: true)
    }

    /// The interval ended (a layout pass, or an update, as the list leaves it): the next one starts
    /// empty. The list ends it at the same points whether or not a probe samples it.
    mutating func reset() {
        explained = 0
        pending = 0
        held = 0
        owed.removeAll(keepingCapacity: true)
    }
}
