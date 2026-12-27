#if os(iOS)
import UIKit

/// A tap on a row, and the hold whose menu took the touch: its release opens no row, as a UIKit list's cell is not
/// selected once its menu has taken the touch. The list's tap recognizer recognizes alongside every other and has no
/// longest hold, so it recognized at the release of a hold whose menu the release presented. The hold probes at
/// ec2023a6 and 688e44ee, in both lists: the menu interaction's discrete recognizers recognize 420 to 434 ms after the
/// touch (the UIKit list's at 420 to 425), and a release after that presents the menu, built as it opens. The UIKit row
/// button's touch is cancelled then and the row stays; the Metal list opened the workspace under the menu (holds of
/// 0.45 to 0.7 s), and opened it after a menu that built nil (a row removed by a live update mid-hold: the preview
/// settles back with no menu). A release before (holds of 0.2 to 0.38 s) opens the row in both lists.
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
    /// no menu has taken it yet.
    public func touchBegan() {
        menuOpenedInTouch = false
        menuRecognizersBegan = []
        menuAskedRow = nil
    }

    /// The recognizers `addInteraction` gave the scroll view for the menu, watched for the moment the menu takes the
    /// touch (their class is the system's own, never named here).
    func watchMenuRecognizers(_ recognizers: [UIGestureRecognizer]) {
        menuRecognizers = recognizers
        for recognizer in recognizers { recognizer.addTarget(self, action: #selector(menuRecognizerChanged(_:))) }
    }

    @objc private func menuRecognizerChanged(_ recognizer: UIGestureRecognizer) {
        menuRecognizer(ObjectIdentifier(recognizer), changedTo: recognizer.state)
    }

    /// A menu recognizer's new state: one that recognizes without having begun (a discrete one) is the menu taking the
    /// touch. A continuous one (the one that watches the touch's length, begun as the menu is asked for) ends with the
    /// touch, and takes nothing; the hold's asked-for row is let go then (`+HeldRowGone`: a menu shown after the
    /// release is followed by `menusShown`).
    public func menuRecognizer(_ id: ObjectIdentifier, changedTo state: UIGestureRecognizer.State) {
        switch state {
        case .began, .changed: menuRecognizersBegan.insert(id)
        case .ended where !menuRecognizersBegan.contains(id): menuOpenedInTouch = true
        case .ended, .cancelled: menuAskedRow = nil
        default: break
        }
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        touchBegan()
        return true
    }
}
#endif
