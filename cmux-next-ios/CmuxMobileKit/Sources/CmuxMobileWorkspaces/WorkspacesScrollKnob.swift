#if os(iOS)
import UIKit

/// The Workspaces list's scroll indicator drawn by the app (`WorkspacesIndicatorMode.app`): where
/// the screen is in the whole list, and dragged to scroll the whole list.
///
/// The list holds a window of pages (`WorkspacesListPages`), and the system's indicator on a list
/// that long shows the place in the rows it holds: it ran its whole track every three pages. This
/// one is placed from where the list is among all its rows (`WorkspacesListGeometry`), which costs
/// three counts and the length of the rows held. No row is read or measured for it.
///
/// It is a subview of the list, placed after each layout pass as the system's is. It shows while
/// a finger moves the list and fades after. A finger held on it takes it: it follows the finger,
/// and the list goes to that place (`seek`, `WorkspacesListPlace`). Inside the pages held that is
/// an offset. Outside them the list is asked for the pages there, and the rows show when they are
/// in: until then the rows on screen stay. Nothing is blank at any point: the list never scrolls
/// to where it holds no row.
///
/// With VoiceOver on, the system's indicator stays: VoiceOver reads and adjusts that one
/// (`WorkspacesIndicatorMode.current`).
@MainActor
final class WorkspacesScrollKnob: NSObject {
    private weak var list: UICollectionView?
    private let view = UIView()
    private let bar = UIView()
    private var press: UILongPressGestureRecognizer?
    /// The strip of the list that takes a finger for the indicator while it shows (the list hit
    /// tests it first: `WorkspacesCollectionView.hitTest`).
    var touchView: UIView { view }

    /// Where the list is among all its rows, and sending it to a place among them (the list's
    /// owner: `WorkspacesListPlace`).
    var geometry: (() -> WorkspacesListGeometry?)?
    var seek: ((CGFloat) -> Void)?
    /// A finger took the indicator.
    var grabbed: (() -> Void)?

    /// The app draws the indicator.
    private(set) var isOn = false
    private var isShown = false
    /// A fade is waiting for its moment (`fadeLater`); a new reason to stay on screen calls it off.
    private var fadeWaits = false
    /// A finger holds the indicator: where on it, and where its top is.
    private var drag: (grab: CGFloat, top: CGFloat)?
    var isDragged: Bool { drag != nil }
    /// A finger at `point` (in the list's space) is the indicator's: it holds it, or it is on it
    /// while it shows.
    func takes(_ point: CGPoint) -> Bool {
        isDragged || (isShown && view.isUserInteractionEnabled && view.frame.contains(point))
    }

    /// How wide the indicator is, at rest and under a finger, its gap to the list's edge, and the
    /// strip of the list around it that takes the finger.
    static let width: CGFloat = 3
    static let heldWidth: CGFloat = 7
    static let edge: CGFloat = 3
    static let reach = CGSize(width: 28, height: 10)
    /// How long it stays after the list rests, and how long it takes to go.
    static let rest: TimeInterval = ProcessInfo.processInfo.environment["CMUX_KNOB_PROBE_REST"].flatMap(TimeInterval.init) ?? 0.8
    static let fade: TimeInterval = 0.3
    /// How long a finger rests on it before it is taken (a tap or a swipe that starts there
    /// scrolls the list as anywhere else).
    static let hold: TimeInterval = 0.15

    func attach(to list: UICollectionView) {
        self.list = list
        view.isHidden = true
        view.alpha = 0
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = true
        view.accessibilityIdentifier = "workspaces.knob.probe"
        // Over the cells, whatever order the list adds them in.
        view.layer.zPosition = 1000
        bar.isUserInteractionEnabled = false
        // The system indicator's own tones, read off screenshots of it over the list's rows: 128 of
        // 255 on the dark rows' black, 166 on the light rows' white.
        bar.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.5) : UIColor(white: 0, alpha: 0.36) }
        view.addSubview(bar)
        list.addSubview(view)
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.minimumPressDuration = Self.hold
        press.delegate = self
        view.addGestureRecognizer(press)
        self.press = press
    }

    /// Whether the app draws the list's indicator, read with each model the list is given, so the
    /// setting and VoiceOver take effect with the list's next change. (The list's own indicator is
    /// shown or not by `WorkspacesListPlace.refresh`.)
    func refreshMode(_ on: Bool) {
        guard on != isOn else { return }
        isOn = on
        if !on {
            drag = nil
            hide(animated: false)
        }
    }

    // MARK: Where it is

    /// Where the track starts, from the top of the list's bounds.
    private func trackStart(_ list: UIScrollView) -> CGFloat { list.safeAreaInsets.top + list.verticalScrollIndicatorInsets.top }

    /// After each layout pass of the list: the indicator at its place on screen, in the list's
    /// own (scrolling) space. Nothing while it is not shown.
    func place() {
        guard isOn, isShown, let list, let geometry = geometry?() else { return }
        guard geometry.scrolls else { return hide(animated: false) }
        let length = geometry.bar.length
        let top = drag?.top ?? geometry.bar.top
        let safe = list.safeAreaInsets, bounds = list.bounds
        let leftToRight = list.effectiveUserInterfaceLayoutDirection == .leftToRight
        let x = leftToRight ? bounds.maxX - safe.right - Self.reach.width : bounds.minX + safe.left
        let frame = CGRect(x: x, y: bounds.minY + trackStart(list) + top - Self.reach.height, width: Self.reach.width,
                           height: length + Self.reach.height * 2)
        if view.frame != frame { view.frame = frame }
        let wide = drag == nil ? Self.width : Self.heldWidth
        let barFrame = CGRect(x: leftToRight ? Self.reach.width - Self.edge - wide : Self.edge, y: Self.reach.height, width: wide, height: length)
        if bar.frame != barFrame {
            bar.frame = barFrame
            bar.layer.cornerRadius = wide / 2
        }
    }

    /// The indicator as it is drawn now, from the top of the list's bounds (the bench's readout);
    /// nil while it does not show.
    var drawn: (y: CGFloat, length: CGFloat, alpha: CGFloat, width: CGFloat)? {
        guard isOn, isShown, let list else { return nil }
        return (view.frame.minY + bar.frame.minY - list.bounds.minY, bar.frame.height, view.alpha, bar.frame.width)
    }

    // MARK: Showing and going

    /// The list moved: shown while a finger moves it (or its coast).
    func scrolled(byFinger: Bool) {
        guard isOn, byFinger else { return }
        show()
    }

    /// The list came to rest: the indicator goes a moment later.
    func rested() {
        guard isOn, isShown, drag == nil else { return }
        fadeLater()
    }

    /// Shown for a moment (`flashScrollIndicators`). False: the app draws no indicator now.
    func flash() -> Bool {
        guard isOn else { return false }
        show()
        fadeLater()
        return true
    }

    private func show() {
        stay()
        guard !isShown, geometry?()?.scrolls == true else { return }
        isShown = true
        view.isHidden = false
        view.isUserInteractionEnabled = true
        place()
        UIView.animate(withDuration: 0.1, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) { self.view.alpha = 1 }
    }

    private func stay() {
        guard fadeWaits else { return }
        fadeWaits = false
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(fadeNow), object: nil)
    }

    private func fadeLater() {
        stay()
        fadeWaits = true
        perform(#selector(fadeNow), with: nil, afterDelay: Self.rest, inModes: [.common])
    }

    @objc private func fadeNow() {
        fadeWaits = false
        guard drag == nil else { return }
        hide(animated: true)
    }

    private func hide(animated: Bool) {
        guard isShown else { return }
        isShown = false
        view.isUserInteractionEnabled = false
        guard animated else {
            view.alpha = 0
            view.isHidden = true
            return
        }
        UIView.animate(withDuration: Self.fade, delay: 0, options: [.beginFromCurrentState]) { self.view.alpha = 0 } completion: { [weak self] _ in
            guard let self, !isShown else { return }
            view.isHidden = true
        }
    }

    /// The indicator widening under a finger, or settling back: at once under Reduce Motion. (Its fades in and
    /// out stay: a fade is not motion.)
    private func placeMoving() {
        guard !UIAccessibility.isReduceMotionEnabled else { return place() }
        UIView.animate(withDuration: 0.15, delay: 0, options: [.beginFromCurrentState]) { self.place() }
    }

    // MARK: A finger on it

    @objc private func pressed(_ press: UILongPressGestureRecognizer) {
        guard isOn, let list, let geometry = geometry?() else { return }
        // On the track: the finger in the list's space, less how far the list is scrolled.
        let y = press.location(in: list).y - list.bounds.minY - trackStart(list)
        switch press.state {
        case .began:
            let (top, length) = geometry.bar
            drag = (min(max(y - top, 0), length), top)
            stay()
            // A coast ends under the finger, as it does anywhere on the list.
            list.setContentOffset(list.contentOffset, animated: false)
            // The list's own drag runs beside the hold (`shouldRecognizeSimultaneouslyWith`); it
            // ends here, begun (a finger that caught the coast) or not, so the indicator alone
            // follows this finger.
            list.panGestureRecognizer.isEnabled = false
            list.panGestureRecognizer.isEnabled = true
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            grabbed?()
            placeMoving()
        case .changed:
            guard let grab = drag?.grab else { return }
            let top = min(max(y - grab, WorkspacesListGeometry.pad), WorkspacesListGeometry.pad + geometry.travel)
            drag = (grab, top)
            seek?(geometry.place(barTop: top))
            place()
        case .ended, .cancelled, .failed:
            guard drag != nil else { return }
            drag = nil
            placeMoving()
            fadeLater()
        default:
            break
        }
    }
}

extension WorkspacesScrollKnob: UIGestureRecognizerDelegate {
    /// A finger that lands on the indicator while the list coasts catches the list, and the list's
    /// drag begins at once; alone it would keep the hold from ever taking the indicator (the finger
    /// then scrolled the list, or the row under it opened its menu). The hold runs beside it, and
    /// ends it when it takes the indicator (`pressed`).
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other === list?.panGestureRecognizer
    }
}
#endif
