import AppKit

/// The lifted content of a block drag: a group's header and member rows, each at its offset from the block's top.
///
/// The card is cut to its header and three rows while it is held (`DragLiftView.cap`), and the list's window shows
/// only part of a tall group at its lift and its landing. A row gets its view when it can first be seen
/// (`show(first:)`, `show(_:)`), so a lift costs the rows on screen, not the group's members (Aziz 2026-12-07: a
/// group's drag "took a few seconds after the start of the drag gesture to get moving"). A view made stays.
final class SidebarLiftBlockView: NSView {
    /// One row of the block: its frame in the block and what draws it.
    struct Row {
        var frame: NSRect
        var make: @MainActor () -> NSView?
    }

    /// The rows without a view yet, top to bottom.
    private var waiting: [Row] = []
    /// The views that draw over the rows (a group's rail): a row's view goes under the first of them.
    private var above: NSView?

    nonisolated override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Whether a row of the block has no view yet.
    var hasWaitingRows: Bool { !waiting.isEmpty }

    /// Takes the block's rows (top to bottom); none has a view until it is shown. `above`: the first of the views
    /// already added that draw over the rows.
    func setRows(_ rows: [Row], under above: NSView?) {
        waiting = rows
        self.above = above
    }

    /// Gives the block's first `count` rows their views: the rows the cut card shows wherever it is. A row with no
    /// height is not counted, as the cut does not count it (`SidebarGroupDragPlan.cardHeight`).
    func show(first count: Int) {
        var (end, left) = (0, count)
        while end < waiting.count, left > 0 {
            if waiting[end].frame.height > 0 { left -= 1 }
            end += 1
        }
        let shown = Array(waiting[..<end])
        waiting.removeFirst(end)
        for row in shown { add(row) }
    }

    /// Gives every row that reaches into `rect` (the block's coordinates) its view. An empty `rect` shows nothing.
    func show(_ rect: NSRect) {
        guard !waiting.isEmpty, !rect.isEmpty else { return }
        var kept: [Row] = []
        for row in waiting {
            if row.frame.maxY > rect.minY, row.frame.minY < rect.maxY { add(row) } else { kept.append(row) }
        }
        waiting = kept
    }

    /// Gives every row its view (a list with no window to cut the card).
    func showAll() {
        let rows = waiting
        waiting = []
        for row in rows { add(row) }
    }

    private func add(_ row: Row) {
        guard let view = row.make() else { return }
        view.frame = row.frame
        view.autoresizingMask = [.width]
        if let above, above.superview === self {
            addSubview(view, positioned: .below, relativeTo: above)
        } else {
            addSubview(view)
        }
    }
}
