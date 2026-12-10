#if os(iOS)
import UIKit

/// A list's scroll indicator drawn by the app, for a list that holds a window of its rows: where
/// the screen is in the whole list, and dragged to scroll the whole list. The Workspaces list's
/// (`WorkspacesIndicatorMode.app`) and the agent chat's (`ChatIndicatorMode.app`).
///
/// The system's indicator on a list as long as the rows it holds shows the place in those: it ran
/// its whole track every three pages of workspaces. This one is placed from where the list is
/// among all its rows (`ListPlaceGeometry`), which costs three counts and the length of the rows
/// held. No row is read or measured for it.
///
/// It is a subview of the list, placed after each layout pass as the system's is. It shows while
/// a finger moves the list and fades after. A finger held on it takes it: it follows the finger,
/// and the list goes to that place (`seek`, the list's owner). Inside the rows held that is an
/// offset. Outside them the list is asked for the rows there, and they show when they are in:
/// until then the rows on screen stay.
///
/// With VoiceOver on, the system's indicator stays: VoiceOver reads and adjusts that one (the
/// owner's `refreshMode`).
@MainActor
public final class ListScrollKnob: NSObject {
    private weak var list: UICollectionView?
    private let view = UIView()
    private let bar = UIView()
    private var press: UILongPressGestureRecognizer?
    /// The strip of the list that takes a finger for the indicator while it shows (the list hit
    /// tests it first, in its own `hitTest`).
    public var touchView: UIView { view }

    /// Where the list is among all its rows, and sending it to a place among them (the list's
    /// owner).
    public var geometry: (() -> ListPlaceGeometry?)?
    public var seek: ((CGFloat) -> Void)?
    /// A finger took the indicator, and let it go.
    public var grabbed: (() -> Void)?
    public var released: (() -> Void)?

    /// Scrub then land (the chat's `ChatIndicatorMode.scrub`): while a finger holds the indicator
    /// the list is not sent after it. `scrubbed` is told each place the finger passes (the list
    /// follows only inside the rows it holds), a label beside the indicator says where in the whole
    /// chat the finger is (`bubbleText`), and `settle` is called once, when the finger slows to a
    /// pause (`dwell`) or lets go: the list goes to the place in one move.
    public var scrubs = false
    public var scrubbed: ((CGFloat) -> Void)?
    public var settle: ((CGFloat) -> Void)?
    public var bubbleText: ((CGFloat) -> String?)?
    /// How long the finger rests (moves less than `restless` of the track) before the list goes to
    /// where it is.
    public static let dwell: TimeInterval = 0.12
    public static let restless: CGFloat = 0.004
    private var lastPlace: CGFloat = 0
    private var armedPlace: CGFloat = 0
    private var dwellWaits = false
    private let bubble = UIView()
    private let bubbleLabel = UILabel()

    /// The app draws the indicator.
    public private(set) var isOn = false
    private var isShown = false
    /// A fade is waiting for its moment (`fadeLater`); a new reason to stay on screen calls it off.
    private var fadeWaits = false
    /// A finger holds the indicator: where on it, and where its top is.
    fileprivate var drag: (grab: CGFloat, top: CGFloat)?
    public var isDragged: Bool { drag != nil }
    /// A finger at `point` (in the list's space) is the indicator's: it holds it, or it is on it
    /// while it shows.
    public func takes(_ point: CGPoint) -> Bool {
        isDragged || (isShown && view.isUserInteractionEnabled && view.frame.contains(point))
    }

    /// How wide the indicator is, at rest and under a finger, its gap to the list's edge, and the
    /// strip of the list around it that takes the finger.
    public static let width: CGFloat = 3
    public static let heldWidth: CGFloat = 7
    public static let edge: CGFloat = 3
    public static let reach = CGSize(width: 28, height: 10)
    /// How long it stays after the list rests, and how long it takes to go.
    public static let rest: TimeInterval = 0.8
    public static let fade: TimeInterval = 0.3
    /// How long a finger rests on it before it is taken (a tap or a swipe that starts there
    /// scrolls the list as anywhere else).
    public static let hold: TimeInterval = 0.15

    public func attach(to list: UICollectionView) {
        self.list = list
        view.isHidden = true
        view.alpha = 0
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        // Over the cells, whatever order the list adds them in.
        view.layer.zPosition = 1000
        bar.isUserInteractionEnabled = false
        // The system indicator's own tones, read off screenshots of it over the list's rows: 128 of
        // 255 on the dark rows' black, 166 on the light rows' white.
        bar.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.5) : UIColor(white: 0, alpha: 0.36) }
        view.addSubview(bar)
        list.addSubview(view)
        bubble.isHidden = true
        bubble.alpha = 0
        bubble.isUserInteractionEnabled = false
        bubble.isAccessibilityElement = false
        bubble.layer.zPosition = 1001
        bubble.layer.cornerRadius = 14
        bubble.layer.cornerCurve = .continuous
        bubble.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.18, alpha: 0.96) : UIColor(white: 1, alpha: 0.96) }
        bubble.layer.shadowColor = UIColor.black.cgColor
        bubble.layer.shadowOpacity = 0.18
        bubble.layer.shadowRadius = 6
        bubble.layer.shadowOffset = CGSize(width: 0, height: 2)
        bubbleLabel.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        bubbleLabel.textColor = .label
        bubbleLabel.textAlignment = .center
        bubble.addSubview(bubbleLabel)
        list.addSubview(bubble)
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.minimumPressDuration = Self.hold
        press.delegate = self
        view.addGestureRecognizer(press)
        self.press = press
    }

    /// Whether the app draws the list's indicator, read with each model the list is given, so the
    /// setting and VoiceOver take effect with the list's next change. (The list's own indicator is
    /// shown or not by its owner.)
    public func refreshMode(_ on: Bool) {
        guard on != isOn else { return }
        isOn = on
        if !on {
            drag = nil
            cancelDwell()
            bubble.isHidden = true
            hide(animated: false)
        }
    }

    // MARK: Where it is

    /// What the track keeps from the list's bounds: its start from their top, and the indicator's
    /// side from theirs. Nil: the system indicator's own on a list that adds its safe area (the
    /// bars, then the list's indicator insets). A list that sets the whole of its indicator's
    /// insets by hand (`runVerticalIndicator`, the agent chat) gives those.
    public var edges: ((UIScrollView) -> (top: CGFloat, left: CGFloat, right: CGFloat))?

    private func trackEdges(_ list: UIScrollView) -> (top: CGFloat, left: CGFloat, right: CGFloat) {
        if let edges { return edges(list) }
        let safe = list.safeAreaInsets
        return (safe.top + list.verticalScrollIndicatorInsets.top, safe.left, safe.right)
    }

    /// Where the track starts, from the top of the list's bounds.
    private func trackStart(_ list: UIScrollView) -> CGFloat { trackEdges(list).top }

    /// After each layout pass of the list: the indicator at its place on screen, in the list's
    /// own (scrolling) space. Nothing while it is not shown.
    public func place() {
        guard isOn, isShown, let list, let geometry = geometry?() else { return }
        guard geometry.scrolls else { return hide(animated: false) }
        let length = geometry.bar.length
        let top = drag?.top ?? geometry.bar.top
        let edges = trackEdges(list), bounds = list.bounds
        let leftToRight = list.effectiveUserInterfaceLayoutDirection == .leftToRight
        let x = leftToRight ? bounds.maxX - edges.right - Self.reach.width : bounds.minX + edges.left
        let frame = CGRect(x: x, y: bounds.minY + edges.top + top - Self.reach.height, width: Self.reach.width,
                           height: length + Self.reach.height * 2)
        if view.frame != frame { view.frame = frame }
        let wide = drag == nil ? Self.width : Self.heldWidth
        let barFrame = CGRect(x: leftToRight ? Self.reach.width - Self.edge - wide : Self.edge, y: Self.reach.height, width: wide, height: length)
        if bar.frame != barFrame {
            bar.frame = barFrame
            bar.layer.cornerRadius = wide / 2
        }
        placeBubble(list: list, frame: frame, top: top, length: length, bounds: bounds, edges: edges)
    }

    /// The label of a scrub, beside the indicator at its height, inside the track.
    private func placeBubble(list: UIScrollView, frame: CGRect, top: CGFloat, length: CGFloat, bounds: CGRect,
                             edges: (top: CGFloat, left: CGFloat, right: CGFloat)) {
        guard scrubs, drag != nil, let text = bubbleText?(lastPlace) else {
            hideBubble()
            return
        }
        if bubbleLabel.text != text { bubbleLabel.text = text }
        let size = bubbleLabel.sizeThatFits(CGSize(width: 240, height: 40))
        let width = size.width + 24, height: CGFloat = 30
        bubbleLabel.frame = CGRect(x: 12, y: (height - size.height) / 2, width: size.width, height: size.height)
        let leftToRight = list.effectiveUserInterfaceLayoutDirection == .leftToRight
        let barSide = leftToRight ? frame.maxX - Self.reach.width + Self.edge : frame.minX + Self.reach.width - Self.edge
        let x = leftToRight ? barSide - Self.heldWidth - 14 - width : barSide + Self.heldWidth + 14
        let centre = bounds.minY + edges.top + top + length / 2
        let y = min(max(centre - height / 2, bounds.minY + edges.top), bounds.maxY - height)
        let target = CGRect(x: x, y: y, width: width, height: height)
        if bubble.frame != target { bubble.frame = target }
        guard bubble.isHidden || bubble.alpha < 1 else { return }
        bubble.isHidden = false
        move(0.12) { self.bubble.alpha = 1 }
    }

    private func hideBubble() {
        guard !bubble.isHidden else { return }
        move(0.15) { self.bubble.alpha = 0 } completion: { [weak self] _ in
            guard let self, drag == nil else { return }
            bubble.isHidden = true
        }
    }

    /// The indicator as it is drawn now, from the top of the list's bounds (the bench's readout);
    /// nil while it does not show.
    public var drawn: (y: CGFloat, length: CGFloat, alpha: CGFloat, width: CGFloat)? {
        guard isOn, isShown, let list else { return nil }
        return (view.frame.minY + bar.frame.minY - list.bounds.minY, bar.frame.height, view.alpha, bar.frame.width)
    }

    // MARK: Showing and going

    /// The list moved: shown while a finger moves it (or its coast).
    public func scrolled(byFinger: Bool) {
        guard isOn, byFinger else { return }
        show()
    }

    /// The list came to rest: the indicator goes a moment later.
    public func rested() {
        guard isOn, isShown, drag == nil else { return }
        fadeLater()
    }

    /// Shown for a moment (`flashScrollIndicators`). False: the app draws no indicator now.
    public func flash() -> Bool {
        guard isOn else { return false }
        show()
        fadeLater()
        return true
    }

    fileprivate func show() {
        stay()
        guard !isShown, geometry?()?.scrolls == true else { return }
        isShown = true
        view.isHidden = false
        view.isUserInteractionEnabled = true
        place()
        move(0.1) { self.view.alpha = 1 }
    }

    fileprivate func stay() {
        guard fadeWaits else { return }
        fadeWaits = false
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(fadeNow), object: nil)
    }

    fileprivate func fadeLater() {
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
        bubble.isHidden = true
        bubble.alpha = 0
        view.isUserInteractionEnabled = false
        guard animated else {
            view.alpha = 0
            view.isHidden = true
            return
        }
        move(Self.fade) { self.view.alpha = 0 } completion: { [weak self] _ in
            guard let self, !isShown else { return }
            view.isHidden = true
        }
    }

    // MARK: A finger on it

    /// The finger rests: the list goes to where it is (`settle`). Armed again by each move of
    /// more than `restless` of the track.
    private func armDwell() {
        cancelDwell()
        dwellWaits = true
        perform(#selector(dwellNow), with: nil, afterDelay: Self.dwell, inModes: [.common])
    }

    private func cancelDwell() {
        guard dwellWaits else { return }
        dwellWaits = false
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(dwellNow), object: nil)
    }

    @objc private func dwellNow() {
        dwellWaits = false
        guard drag != nil, scrubs else { return }
        settle?(lastPlace)
    }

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
            lastPlace = geometry.place(barTop: top)
            armedPlace = lastPlace
            move(0.15) { self.place() }
        case .changed:
            guard let grab = drag?.grab else { return }
            let top = min(max(y - grab, ListPlaceGeometry.pad), ListPlaceGeometry.pad + geometry.travel)
            drag = (grab, top)
            let at = geometry.place(barTop: top)
            if scrubs {
                lastPlace = at
                scrubbed?(at)
                if abs(at - armedPlace) > Self.restless {
                    armedPlace = at
                    armDwell()
                }
            } else {
                seek?(at)
            }
            place()
        case .ended, .cancelled, .failed:
            guard drag != nil else { return }
            if scrubs, press.state == .ended {
                cancelDwell()
                settle?(lastPlace)
            } else {
                cancelDwell()
            }
            drag = nil
            released?()
            move(0.15) { self.place() }
            fadeLater()
        default:
            break
        }
    }
}

#if DEBUG
extension ListScrollKnob {
    /// A bench's finger takes the indicator and puts it at `share` of its travel (0 the top, 1 the
    /// end), as `pressed` does for a finger held on it and moved there, with no touch.
    public func holdForBench(at share: CGFloat) {
        guard isOn, let geometry = geometry?(), geometry.scrolls else { return }
        let top = ListPlaceGeometry.pad + min(max(share, 0), 1) * geometry.travel
        show()
        drag = (0, top)
        stay()
        grabbed?()
        let at = geometry.place(barTop: top)
        if scrubs {
            lastPlace = at
            armedPlace = at
            scrubbed?(at)
            armDwell()
        } else {
            seek?(at)
        }
        place()
    }

    /// The bench's finger, held on the indicator, is at `share` of its travel now: as `pressed`
    /// does for each move of a finger on it.
    public func moveForBench(to share: CGFloat) {
        guard isOn, drag != nil, let geometry = geometry?(), geometry.scrolls else { return }
        let top = ListPlaceGeometry.pad + min(max(share, 0), 1) * geometry.travel
        drag = (0, top)
        let at = geometry.place(barTop: top)
        if scrubs {
            lastPlace = at
            scrubbed?(at)
            if abs(at - armedPlace) > Self.restless {
                armedPlace = at
                armDwell()
            }
        } else {
            seek?(at)
        }
        place()
    }

    /// That finger lifts.
    public func releaseForBench() {
        guard drag != nil else { return }
        cancelDwell()
        drag = nil
        released?()
        place()
        fadeLater()
    }
}
#endif

extension ListScrollKnob: UIGestureRecognizerDelegate {
    /// A finger that lands on the indicator while the list coasts catches the list, and the list's
    /// drag begins at once; alone it would keep the hold from ever taking the indicator (the finger
    /// then scrolled the list, or the row under it opened its menu). The hold runs beside it, and
    /// ends it when it takes the indicator (`pressed`).
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other === list?.panGestureRecognizer
    }

    /// A change of the indicator's own look, animated unless Reduce Motion is on (then it is made at once).
    private func move(_ seconds: TimeInterval, _ change: @escaping () -> Void, completion: ((Bool) -> Void)? = nil) {
        guard !UIAccessibility.isReduceMotionEnabled else {
            change()
            completion?(true)
            return
        }
        UIView.animate(withDuration: seconds, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: change, completion: completion)
    }
}
#endif
