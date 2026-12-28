#if os(iOS)
@preconcurrency import CmuxMetalList
import CmuxMobileDesign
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
        list.menuOffered = { [weak self] id in self?.menuOffered(id) ?? false }
        holdPress.onEnd = { [weak self] in self?.menuHold(nil) }
        holdPress.onPressDue = { [weak self] point in self?.pressDue(at: point) }
        holdPress.onPrepareDue = { [weak self] point in self?.prepareDue(at: point) }
        list.scrollView.addGestureRecognizer(holdPress)
        for recognizer in list.scrollView.gestureRecognizers ?? [] {
            recognizer.addTarget(self, action: #selector(probeRecognizer(_:)))
        }
    }

    @objc func probeRecognizer(_ recognizer: UIGestureRecognizer) {
        NSLog("PRESS-PROBE recognizer \(type(of: recognizer)) state=\(recognizer.state.rawValue) t=\(CACurrentMediaTime())")
    }

    /// A hold on `id` offers its menu as the UIKit list's does (rows and group headers), asked as the hold begins; the
    /// menu is built as it opens (`menu(for:)`). Any press goes then but the hold's own, set just before (`menuHold`),
    /// which goes at the lift.
    func menuOffered(_ id: String) -> Bool {
        if holdPress.rowID == nil || pressedID != holdPress.rowID { clearPress() }
        guard let item = items[id] else { return false }
        switch item {
        case .row, .group: return true
        default: return false
        }
    }

    /// The hold's press on row `id` (nil: the hold lifted or ended, its press let go). It comes as the menu's ask does
    /// (`MetalListView.onMenuHold`), the menu built only as it opens: another press showing (a group header's tap fill)
    /// is let go as it takes over; the row's own press is kept. An open swipe and a drag are left as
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
        // Shown already, by the touch delay's press (`pressDue`): the ask that follows keeps it.
        if holdPress.rowID == id, pressedID == id { return }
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

    /// The finger has stayed on a row for the scroll view's touch delay (`WorkspacesMetalHoldPress.pressDelay`): its
    /// press shows now, drawn in this turn's commit, as the UIKit list's cell highlights when its scroll view hands the
    /// cell the delayed touch. The menu's ask comes 8 to 25 ms after that moment and found the row plain: the Metal gray
    /// showed 2 to 39 ms after the UIKit row's in every drag and menu clip at fd79f5a4. `point`: in the scroll view.
    func pressDue(at point: CGPoint) {
        guard let list, list.contextMenu != nil, !list.scrollView.isDragging,
              let row = list.engine.row(at: list.convert(point, from: list.scrollView)) else { return }
        NSLog("PRESS-PROBE pressDue row=\(row.id) t=\(CACurrentMediaTime())")
        menuHold(row.id)
        guard holdPress.rowID == row.id else { NSLog("PRESS-PROBE pressDue not held"); return }
        // The pressed image goes up in a commit of its own, as a cell's highlight does; the press's frame, which waits
        // for the GPU in its transaction, takes it down as it shows (`MetalListView.standInPressImage`).
        let stood = list.standInPressImage(row.id, backdrop: CmuxMobileTheme.standard.colors.bg.uiColor)
        let drew = list.drawWithCommit(waitsForDrawable: false)
        NSLog("PRESS-PROBE pressDue stoodIn=\(stood) drew=\(drew) serial=\(list.surface.frameSerial) t=\(CACurrentMediaTime())")
    }

    /// The finger has stayed on a row past a tap's length (`WorkspacesMetalHoldPress.prepareDelay`): the row's images,
    /// plain and pressed, start drawing on the GPU, so the pressed one stands in for the press as it shows
    /// (`MetalListView.standInPressImage`).
    func prepareDue(at point: CGPoint) {
        guard let list, list.contextMenu != nil, swipe == nil, !list.scrollView.isDragging else { return }
        list.prepareHoldImages(at: point)
    }
}

/// Watches the list's touches, recognizing nothing and holding no one up. It reports a finger that stayed put for the
/// scroll view's touch delay (`onPressDue`: the hold's press shows then) and the end of every touch (`onEnd`: the end
/// of a hold that never lifted, a finger let go before its menu or a menu with nothing in it). It never leaves
/// `.possible` while the finger is down: a long press recognizer on the list began only at the touch's end, held by the
/// menu interaction (the touch logs of the hold probe at fd79f5a4), and one that began would take part in the scroll's,
/// the drag's and the menu's exclusions.
final class WorkspacesMetalHoldPress: UIGestureRecognizer {
    /// The scroll view's touch delay: a UICollectionView's cell gets its touch, and highlights, this long after the
    /// touch-down (149 to 156 ms in the parity runs' logs at fd79f5a4).
    nonisolated static let pressDelay: TimeInterval = 0.15
    /// When the row's images start drawing (`onPrepareDue`): past a tap's length, so a tap draws none.
    nonisolated static let prepareDelay: TimeInterval = 0.10
    /// How far the finger may move before the press is off (a scroll or a drag), as UILongPressGestureRecognizer's.
    nonisolated static let allowableMovement: CGFloat = 10
    /// The row the hold's press is on (`menuHold`).
    var rowID: String?
    var onEnd: (() -> Void)?
    /// The touch-down's point in the view, once the finger has stayed within `allowableMovement` for `pressDelay`.
    var onPressDue: ((CGPoint) -> Void)?
    var onPrepareDue: ((CGPoint) -> Void)?
    private var start: CGPoint?

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    /// How long from now until the press is due, for a touch that came down at `touchedAt` (the touch's own time:
    /// the event reaches the app 5 to 60 ms after it in the parity runs' logs).
    nonisolated static func delay(touchedAt: TimeInterval, now: TimeInterval) -> TimeInterval {
        max(0, touchedAt + pressDelay - now)
    }

    /// Whether a finger that moved from `start` to `point` is still a press.
    nonisolated static func stillPressing(from start: CGPoint, to point: CGPoint) -> Bool {
        hypot(point.x - start.x, point.y - start.y) <= allowableMovement
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        let scrolling = (view as? UIScrollView).map { $0.isDragging || $0.isDecelerating } ?? false
        guard start == nil, !scrolling, touches.count == 1, (event.allTouches?.count ?? 1) == 1,
              let touch = touches.first else {
            cancelDue()
            return
        }
        start = touch.location(in: view)
        NSLog("PRESS-PROBE touchBegan touchTime=\(touch.timestamp) uptime=\(ProcessInfo.processInfo.systemUptime) t=\(CACurrentMediaTime())")
        // A duration, as a long press recognizer's own: in the common modes, so a list tracking the finger still runs it.
        let wait = Self.delay(touchedAt: touch.timestamp, now: ProcessInfo.processInfo.systemUptime)
        perform(#selector(prepareIsDue), with: nil, afterDelay: max(0, wait - (Self.pressDelay - Self.prepareDelay)),
                inModes: [.common])
        perform(#selector(pressIsDue), with: nil, afterDelay: wait, inModes: [.common])
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let start, let touch = touches.first else { return }
        if !Self.stillPressing(from: start, to: touch.location(in: view)) { cancelDue() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { finish() }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { finish() }
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func reset() {
        super.reset()
        cancelDue()
        start = nil
    }

    @objc private func prepareIsDue() {
        guard let start, state == .possible else { return }
        onPrepareDue?(start)
    }

    @objc private func pressIsDue() {
        NSLog("PRESS-PROBE pressIsDue fired state=\(state.rawValue) t=\(CACurrentMediaTime())")
        guard let start, state == .possible else { return }
        onPressDue?(start)
    }

    private func cancelDue() {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(pressIsDue), object: nil)
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(prepareIsDue), object: nil)
    }

    private func finish() {
        cancelDue()
        start = nil
        onEnd?()
        state = .failed
    }
}
#endif
