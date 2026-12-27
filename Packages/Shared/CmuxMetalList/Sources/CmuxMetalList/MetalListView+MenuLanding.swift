// A menu's dismissal landed on its row's slot: the row draws under the preview before the system takes the preview away.
#if os(iOS)
import CmuxMetalListCore
import UIKit

extension MetalListView {
    /// The menu's end has run (its animator's completions): the dismissal preview has flown back and sits on the row's
    /// slot, showing the row's image, until UIKit takes it out of its window a commit or more later. The row draws under
    /// it now, in this commit, so the preview's removal uncovers the row. Drawn only when the preview left, the row's
    /// frame came a commit after the removal: the slot showed empty for one capture 17 to 62 ms after the completions in
    /// every Metal pin clip (f1, f2, f3, m1, m2, fin22, fin23; one 60 Hz refresh in four of them), never in the UIKit
    /// list's, whose cell is the preview.
    ///
    /// Only where the preview lands: a row the menu's action moved (its slot in the layout now no longer under the
    /// preview's target) stays clear until the preview goes, as before, so it never shows twice. And only after the end's
    /// animation (`animated`): an end without one (a press let go before the menu) leaves the lifted preview where it is,
    /// and the row clear under it until it goes.
    func menuDismissalLanded(_ id: String, animated: Bool) {
        guard animated, menuPreviewsShown[id] != nil, let index = engine.index(of: id),
              let slot = engine.slotFrame(index) else { return }
        let onSlot = menuPreviewViews.allObjects.contains { view in
            guard view.rowID == id, view.window != nil, let target = view.targetCenter else { return false }
            return abs(target.y - slot.midY) < 1
        }
        guard onSlot else { return }
        // The preview's own removal, later, finds no count left and changes nothing (`menuPreview(of:shown:)`).
        menuPreviewsShown[id] = nil
        updatePreviewedRows()
    }
}
#endif
