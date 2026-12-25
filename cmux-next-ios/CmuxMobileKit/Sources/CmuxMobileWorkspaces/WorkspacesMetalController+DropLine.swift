#if os(iOS)
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import UIKit

/// Where a dragged row lands in the Metal list, shown as the UIKit list shows it (`WorkspacesCollection+Drag.swift`,
/// "Between rows: a line says where"): a 3 pt line in the tint as the system's drag dims it (the label colour, as the
/// UIKit list's line and header highlight show in its parity run's video at 69ac7ef7), 20 pt in (44 pt when the gap
/// joins the group above), between the still rows around the place. The engine draws it over the rows
/// (`ListLayoutEngine.contentMark`), as the UIKit list's line view sits over its cells (zPosition 1000): under them, the
/// cells' fill hid the half of it that crosses each cell. The system's drag preview passes over it in both lists.
extension WorkspacesMetalController {
    /// A row's cell in viewport coordinates: its slot without the room above it (a collection view cell's frame).
    func cellFrame(of id: String) -> CGRect? {
        guard let engine = list?.engine, let index = engine.index(of: id), var frame = engine.slotFrame(index) else { return nil }
        let spacing = CGFloat(engine.items[index].row.content(as: WorkspacesMetalContent.self)?.spacingAbove ?? 0)
        frame.origin.y += spacing
        frame.size.height -= spacing
        return frame
    }

    /// The dragged row's index in its section as shown (the slot of its own place).
    func ownIndex(of drag: RowDrag) -> Int? {
        shownSections.first { $0.id == drag.section }?.items.firstIndex(of: drag.id)
    }

    static func draggedGroup(_ drag: RowDrag) -> String? {
        if case let .row(model) = drag.item { return model.workspace.group?.id }
        return nil
    }

    /// The line in the gap before `rows[at]` (the section without the dragged row). `own`: the dragged row, when the
    /// gap is its own place (the line goes at its empty slot's edge).
    func showDropLine(rows: [String], at: Int, inner: Bool, own: String?) {
        guard let list else { return }
        let above = at > 0 ? cellFrame(of: rows[at - 1]) : nil
        let below = at < rows.count ? cellFrame(of: rows[at]) : nil
        let cell = own.flatMap { cellFrame(of: $0) }
        guard let y = WorkspacesListController.dropLineY(above: above, below: below, own: cell, inner: inner) else {
            clearDropLine()
            return
        }
        list.engine.contentMark = Self.dropLine(y: y + CGFloat(list.engine.offset), inner: inner,
                                                width: list.bounds.width, color: presenter.palette(list.engine.appearance).label)
    }

    /// The line's rect and look in content coordinates, the UIKit list's measurements.
    static func dropLine(y: CGFloat, inner: Bool, width: CGFloat, color: ListColor) -> ListHighlight {
        let leading: CGFloat = inner ? 44 : 20
        return ListHighlight(frame: CGRect(x: leading, y: y - 1.5, width: max(width - leading - 20, 0), height: 3),
                             fill: color, radius: 1.5)
    }

    func clearDropLine() {
        list?.engine.contentMark = nil
    }

    /// The line as drawn now (tests, the UI test's probe).
    var dropLineShown: ListHighlight? { list?.engine.contentMark }
}
#endif
