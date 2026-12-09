import AppKit

/// The lifted content of a block drag: a group's header and member rows, each at its offset from the block's top.
///
/// The card is cut to its header and three rows from the frame it lifts in until it lands (`DragLiftView.cap`), and
/// the list's window shows only part of a tall group at its landing. A row gets its view when it can first be seen
/// (`show(first:)`, `show(_:)`), so a lift costs the rows on screen, not the group's members (Aziz 2026-12-07: a
/// group's drag "took a few seconds after the start of the drag gesture to get moving"). A view made stays.
///
/// A row shown while the block is made (`lifting`) may ride on the list's own view of it, which draws the row
/// already (`SidebarListView.lendRowView`): the lift then makes no row view. The list is owed a view of its own for
/// each such row (`owed`, `SidebarListView.fillDragRows`). The rows past the cut get views of the card's own after
/// the lift, one a committed frame (`showNext(above:)`), so a landing finds the rows it shows.
///
/// The block knows its rows by their place in it and asks for a row's frame or view when it shows the row: it keeps
/// no value and no closure a row, so a block of 1,000 rows is made as one of 5 is (user, 2026-12-08: "an open
/// workspace group (especially a large one) takes considerably longer for initial drag movement", spelling
/// corrected).
final class SidebarLiftBlockView: NSView {
    /// The block's rows, by their place in it (0: its first row), top to bottom; no row overlaps another.
    struct Rows {
        var count = 0
        /// The frame of the row at a place, in the block.
        var frame: @MainActor (Int) -> NSRect = { _ in .zero }
        /// What draws the row at a place. `lifting`: the block is being made, at the drag's lift, so the list's own
        /// view of the row may be taken; a row shown later gets a view of the card's own.
        var view: @MainActor (_ place: Int, _ lifting: Bool) -> NSView? = { _, _ in nil }
    }

    /// The block is being made (the lift's turn): `SidebarListLift.content` ends it.
    var lifting = true
    /// The lifted rows whose views the list gave away, to the card or to a row the lift brought into the window
    /// (`SidebarListView.showLookRows`): the list has no view of them until it gets one again.
    var owed: [SidebarRowKey] = []

    private var rows = Rows()
    /// The places of the rows without a view yet.
    private var waiting = IndexSet()
    /// The views the block's rows got, in the order they got them.
    private var shown: [NSView] = []
    /// The views that draw over the rows (a group's rail): a row's view goes under the first of them.
    private var above: NSView?

    nonisolated override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Whether a row of the block has no view yet.
    var hasWaitingRows: Bool { !waiting.isEmpty }

    /// Takes the block's rows; none has a view until it is shown. `above`: the first of the views already added
    /// that draw over the rows.
    func setRows(_ rows: Rows, under above: NSView?) {
        self.rows = rows
        waiting = IndexSet(integersIn: 0..<max(0, rows.count))
        self.above = above
    }

    /// Gives the block's first `count` rows their views: the rows the cut card shows wherever it is. A row with no
    /// height is not counted, as the cut does not count it (`SidebarGroupDragPlan.cardHeight`).
    func show(first count: Int) {
        var left = count
        while left > 0, let place = waiting.first {
            waiting.remove(place)
            let frame = rows.frame(place)
            if frame.height > 0 { left -= 1 }
            add(place, at: frame)
        }
    }

    /// Gives every row that reaches into `rect` (the block's coordinates) its view. An empty `rect` shows nothing.
    /// The rows are found by their order (two searches by y), not by a look at each of them.
    func show(_ rect: NSRect) {
        guard !waiting.isEmpty, !rect.isEmpty else { return }
        let low = firstPlace { $0.maxY > rect.minY }
        let high = firstPlace { $0.minY >= rect.maxY }
        guard low < high else { return }
        let shown = Array(waiting[waiting.indexRange(in: low..<high)])
        waiting.remove(integersIn: low..<high)
        for place in shown { add(place, at: rows.frame(place)) }
    }

    /// Whether the first row without a view stands above `maxY` (the block's coordinates).
    func waits(above maxY: CGFloat) -> Bool {
        guard let place = waiting.first else { return false }
        return rows.frame(place).minY < maxY
    }

    /// Gives the first row without a view its view when it stands above `maxY` (the block's coordinates): one row
    /// of the rows a landing shows, ahead of it. False when no such row waits.
    @discardableResult func showNext(above maxY: CGFloat) -> Bool {
        guard let place = waiting.first else { return false }
        let frame = rows.frame(place)
        guard frame.minY < maxY else { return false }
        waiting.remove(place)
        add(place, at: frame)
        return true
    }

    /// The row views the block's rows got, handed over: the card left the list, and they wait in its pool again
    /// (`SidebarListView.removeCard`). The block keeps none.
    func takeRowViews() -> [SidebarRowView] {
        defer { shown = [] }
        return shown.compactMap { $0 as? SidebarRowView }
    }

    /// Gives every row its view (a list with no window to cut the card).
    func showAll() {
        let shown = Array(waiting)
        waiting.removeAll()
        for place in shown { add(place, at: rows.frame(place)) }
    }

    /// The first place (`rows.count` when none) whose row's frame is `past`: true for every row after one it is true for.
    private func firstPlace(_ past: (NSRect) -> Bool) -> Int {
        var (low, high) = (0, rows.count)
        while low < high {
            let middle = (low + high) / 2
            if past(rows.frame(middle)) { high = middle } else { low = middle + 1 }
        }
        return low
    }

    private func add(_ place: Int, at frame: NSRect) {
        guard let view = rows.view(place, lifting) else { return }
        shown.append(view)
        view.frame = frame
        view.autoresizingMask = [.width]
        if let above, above.superview === self {
            addSubview(view, positioned: .below, relativeTo: above)
        } else {
            addSubview(view)
        }
    }
}
