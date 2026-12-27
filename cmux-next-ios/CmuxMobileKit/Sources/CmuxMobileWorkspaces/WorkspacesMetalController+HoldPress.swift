#if os(iOS)
@preconcurrency import CmuxMetalList
import UIKit

/// A row's press fill under a held finger, as the UIKit list's row button (`RowPressStyle`) shows it: on from the
/// moment the hold passes the scroll view's touch delay until the row lifts (into a drag, or as its menu shows) or the
/// finger lets go. The menu's interaction asks for the row's menu at that moment (`MetalListView.onMenuHold`); the
/// list's own press (`pressed(_:)`, 0.05 s) never begins on a row with a menu, its touch taken by the interaction's
/// recognizer. The parity clips at be014947 showed the UIKit row gray for the 0.25 s before every drag's lift and every
/// menu, and the Metal row plain.
extension WorkspacesMetalController {
    func installHoldPress(on list: MetalListView) {
        list.onMenuHold = { [weak self] id in self?.menuHold(id) }
        holdPress.onEnd = { [weak self] in self?.menuHold(nil) }
        list.scrollView.addGestureRecognizer(holdPress)
    }

    /// The hold's press on row `id` (nil: the hold lifted or ended, its press let go). It comes before the row's menu
    /// is built (`MetalListView.onMenuHold`): another press showing (a group header's tap fill) is let go as it takes
    /// over, as the menu's building let it go before; the row's own press is kept. An open swipe and a drag are left as
    /// they are; at the end only the hold's own press is let go.
    func menuHold(_ id: String?) {
        guard let id else {
            guard let held = holdPress.rowID else { return }
            holdPress.rowID = nil
            if pressedID == held { clearPress() }
            #if DEBUG
            WorkspacesMetalDragHoldProbe.shared.holding(false)
            #endif
            return
        }
        guard swipe == nil, list?.engine.isDragging == false, let item = items[id], case .row = item else { return }
        if pressedID != nil, pressedID != id { clearPress() }
        holdPress.rowID = id
        #if DEBUG
        WorkspacesMetalDragHoldProbe.shared.holding(true)
        #endif
        pressedID = id
        showPress(id)
        #if DEBUG
        WorkspacesMetalDragHoldProbe.shared.timed("pressBegan") { metal?.pressBegan(id, item) }
        #else
        metal?.pressBegan(id, item)
        #endif
    }
}

/// Watches the list's touches and reports when they end, recognizing nothing and holding no one up: the end of a hold
/// that never lifted (a finger let go before its menu, a menu with nothing in it).
final class WorkspacesMetalHoldPress: UIGestureRecognizer {
    /// The row the hold's press is on (`menuHold`).
    var rowID: String?
    var onEnd: (() -> Void)?

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { finish() }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { finish() }
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    private func finish() {
        onEnd?()
        state = .failed
    }
}
#endif
