import AppKit

// Drag-to-reorder for the native Session Info section list: live drop target and the final move
// action on release. Split from `AgentPaneSessionInfoContent` to keep it under the god-file budget.
extension SessionInfoListView {
    /// The section id a drag dropped at `point` (in `view`'s coordinates) would land before, or `"end"`.
    func dropTarget(view: NSView, point: NSPoint) -> String {
        let drop = convert(point, from: view)
        if !items.isEmpty {
            for index in slots.index(at: Double(drop.y))..<items.count {
                guard case .line(let line) = items[index], line.kind == .header || line.reorderable, let candidate = line.id else { continue }
                if Double(drop.y) < slots.tops[index] + slots.extents[index] / 2 { return candidate }
            }
        }
        return "end"
    }

    func move(from id: String, view: NSView, point: NSPoint) {
        let before = dropTarget(view: view, point: point)
        guard before != id else { return }
        ink.act("move:\(id):\(before)", ink.rect(view))
        flushPending()
    }
}
