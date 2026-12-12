import AppKit

// A held row drag reads its drop at each pointer move, and keeps two things from that read: the document move a
// release sends, which names the row the drop is beside (`SidebarListDrag.docTarget`), and the place the gap is
// drawn at, counted among the rows (`target`). When the rows changed under a pointer that did not move (a workspace
// opened or closed while the button was down), both stayed as they were read. The move still named a row of the list
// before: gone, the document refused it and the row went back. And the gap was drawn at the old count among the new
// rows, so a release could land the row one place from the gap it showed. A group drag is rebased on the same change
// (`rebaseGroupDrag`); this is a row's.
extension SidebarListViewComponents {
    /// Reads `drag`'s drop again where its card is, among the rows the list shows now, as the pointer's next move
    /// would. Called when a reload has laid those rows out, so the gap the read maps the card through is the one drawn.
    ///
    /// The drop the drag held still tells a group's end from the place after the group (`SidebarDragGeometry.edgeY`:
    /// one gap means both). No turn back is weighed against it (`forgetTurn`) and a place that refuses the rows does
    /// not keep it (`updateDocDrag`): either would leave a drop found among other rows.
    func rebaseRowDrag(_ drag: Drag) {
        guard drag.group == nil, drag.pinTarget == nil, !drag.removesOnDrop,
              let read = drag.readRevision, read != model.sectionsRevision else { return }
        drag.forgetTurn()
        updateDrag(windowPoint: drag.lastWindowPoint)
    }
}
