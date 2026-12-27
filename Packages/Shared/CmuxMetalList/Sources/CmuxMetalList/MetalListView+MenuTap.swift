#if os(iOS)
import UIKit

/// A tap on a row, and the hold whose menu opened: the release after a menu opened opens no row, as a UIKit list's
/// cell is not selected once its menu has lifted. The list's tap recognizer has no longest hold and the menu took no
/// touch from it: in the hold probe at ec2023a6 a 0.7 s hold showed the row's menu over the workspace its release had
/// opened, and a 1 s hold whose menu built nil (its row gone in a live update during the hold: the preview lifts and
/// settles back with no menu, the finger still down) opened the workspace; the UIKit list stayed on the list in both.
extension MetalListView {
    /// The menu the hold on `id` opens, built now (`contextMenu`); nil, the system settles the preview back with none.
    /// Either way the finger's touch opened a menu.
    public func menuOpens(_ id: String) -> UIMenu? {
        menuOpenedInTouch = true
        return contextMenu?(id)
    }

    /// A tap that ended at `point`: the row's region or the row, unless a menu opened in this touch.
    public func tapEnded(at point: CGPoint) {
        guard !menuOpenedInTouch, let row = engine.row(at: point) else { return }
        if let region = engine.region(at: point)?.region.name { onRegion?(row.id, region) } else { onSelect?(row.id) }
    }

    /// A finger's touch begins on the list (the tap recognizer's, the only recognizer this view is the delegate of):
    /// no menu has opened in it yet.
    public func touchBegan() { menuOpenedInTouch = false }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        touchBegan()
        return true
    }
}
#endif
