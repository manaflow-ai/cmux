#if canImport(UIKit)
import CmuxConversationGeometry
import UIKit

/// The bar of the transcript's own scroll indicator. A class of its own so tools that look for a
/// scroll view's indicator by class name find this one as they find UIKit's.
final class ConversationScrollIndicatorBar: UIView {}

/// Ends an active drag or deceleration before an immediate programmatic scroll.
@MainActor
func cancelConversationScrollMomentum(_ list: UIScrollView) {
    list.setContentOffset(list.contentOffset, animated: false)
    list.panGestureRecognizer.isEnabled = false
    list.panGestureRecognizer.isEnabled = true
}

/// The transcript's own scroll indicator (`devswitch.conversation.knob`, `app`): drawn by the
/// app, at the reader's place in the whole conversation the phone knows
/// (`ConversationScrollKnobModel`). The transcript holds a window of the conversation, and the
/// system's indicator shows the place in that window: it moved and changed length whenever the
/// window's far side was let go or a page came back.
///
/// It looks and behaves as the system's: the same bar on the same track (the scroll view's
/// indicator insets, `ScrollIndicatorEdges`), on whole pixels, shown at once while a finger
/// scrolls or the scroll coasts, gone a second after it rests, wider under a finger that holds
/// it, and dragged to scroll. Its times are the system indicator's, read off it frame by frame
/// (`ChiefScrollKnobTourUITests`). A drag past the rows held scrolls to their edge, and goes on
/// as pages land.
///
/// With VoiceOver on the system's indicator stays, as in the Workspaces list.
@MainActor
final class ConversationScrollKnob: NSObject {
    private weak var list: UIScrollView?
    /// The strip of the list around the bar that takes the finger.
    private let touch = UIView()
    private let bar = ConversationScrollIndicatorBar()
    private var press: UILongPressGestureRecognizer?

    /// The reader's place, for the list as it is laid out now.
    var geometry: (() -> ConversationScrollKnobGeometry?)?
    /// A finger moved the indicator to `place` of the conversation (0 its first message, 1 its
    /// newest).
    var seek: ((CGFloat) -> Void)?
    /// A finger took the indicator, and let it go.
    var grabbed: (() -> Void)?
    var released: (() -> Void)?
    /// The indicator is off screen (it went, or was never shown).
    var hidden: (() -> Void)?

    /// The app draws the indicator (the switch, and no VoiceOver).
    private(set) var isOn = false
    private(set) var isShown = false
    /// A fade is waiting for its moment (`fadeLater`); a new reason to stay on screen calls it off.
    private var fadeWaits = false
    /// How long the waiting fade takes.
    private var fadeTakes = ConversationScrollKnob.fade
    /// A finger holds the indicator: where on it, and where its top is.
    private var drag: (grab: CGFloat, top: CGFloat)?
    var isDragged: Bool { drag != nil }

    /// How wide the bar is, at rest and under a finger, its gap to the list's edge, and the strip
    /// of the list around it that takes the finger (the Workspaces list's indicator, which was
    /// measured against the system's).
    static let width: CGFloat = 3
    static let heldWidth: CGFloat = 7
    static let edge: CGFloat = 3
    static let reach = CGSize(width: 28, height: 10)
    /// How long it stays after the list rests, and how long it takes to go (the system's:
    /// 1.0 s and 0.25 s).
    static let rest: TimeInterval = 1.0
    static let fade: TimeInterval = 0.25
    /// A flash (`flashScrollIndicators`): how long it takes to come, how long after the flash
    /// began it starts to go, and how long it takes to go (the system's: 0.47 s, 1.0 s, 0.47 s).
    static let flashIn: TimeInterval = 0.47
    static let flashStay: TimeInterval = 1.0
    static let flashOut: TimeInterval = 0.47
    /// How long a finger rests on it before it is taken (a tap or a swipe that starts there
    /// scrolls the list as anywhere else).
    static let hold: TimeInterval = 0.15

    /// The host's developer switch (`DevSwitch.conversationKnob`): `system` keeps UIKit's.
    static let switchKey = "devswitch.conversation.knob"
    private var switchedOn: Bool {
        #if DEBUG
        if let modeOverride { return modeOverride }
        #endif
        return UserDefaults.standard.string(forKey: Self.switchKey) != "system"
    }
    #if DEBUG
    /// The bench shows each indicator in one run, without writing the switch.
    var modeOverride: Bool? {
        didSet { refreshMode() }
    }

    /// On screen until the list next rests, for a UI test's finger to find it.
    func benchStay() {
        guard isOn else { return }
        show()
    }
    #endif

    func attach(to list: UIScrollView) {
        self.list = list
        for view in [touch, bar] {
            view.isHidden = true
            view.alpha = 0
            view.isAccessibilityElement = false
            // Over the cells, whatever order the list adds them in.
            view.layer.zPosition = 1000
        }
        touch.isUserInteractionEnabled = false
        bar.isUserInteractionEnabled = false
        // The system indicator's own tones, read off screenshots of it: 128 of 255 on black,
        // 166 on white.
        bar.backgroundColor = UIColor.resolving { $0.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.5) : UIColor(white: 0, alpha: 0.36) }
        list.addSubview(touch)
        list.addSubview(bar)
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.minimumPressDuration = Self.hold
        press.delegate = self
        touch.addGestureRecognizer(press)
        self.press = press
        refreshMode()
    }

    /// Whose indicator the list shows: this one, or the system's.
    func refreshMode() {
        guard let list else { return }
        let on = switchedOn && !UIAccessibility.isVoiceOverRunning
        guard on != isOn || list.showsVerticalScrollIndicator == on else { return }
        isOn = on
        list.showsVerticalScrollIndicator = !on
        if !on {
            drag = nil
            hide(animated: false)
        }
    }

    // MARK: Where it is

    /// The track: where it starts from the top of the list's bounds, how long it is, and the
    /// room UIKit keeps on the indicator's side.
    func track() -> (start: CGFloat, length: CGFloat, left: CGFloat, right: CGFloat)? {
        guard let list, list.bounds.height > 0 else { return nil }
        let insets = list.verticalScrollIndicatorInsets
        // UIKit adds the safe area to the insets unless told not to.
        let safe = list.automaticallyAdjustsScrollIndicatorInsets ? list.safeAreaInsets : .zero
        let start = safe.top + insets.top
        return (start, list.bounds.height - start - safe.bottom - insets.bottom, safe.left + insets.left, safe.right + insets.right)
    }

    /// The bar as it would be drawn now, in the list's own (scrolling) space; nil when the
    /// conversation does not scroll.
    func barFrame() -> CGRect? {
        guard let list, let track = track(), let geometry = geometry?(), geometry.scrolls else { return nil }
        let length = geometry.bar.length
        let top = drag?.top ?? geometry.bar.top
        let wide = drag == nil ? Self.width : Self.heldWidth
        let bounds = list.bounds
        let leftToRight = list.effectiveUserInterfaceLayoutDirection == .leftToRight
        let x = leftToRight ? bounds.maxX - track.right - Self.edge - wide : bounds.minX + track.left + Self.edge
        // On whole pixels of the screen, as the system's is (the list's own offset is on them).
        let scale = max(1, list.traitCollection.displayScale)
        let y = ((track.start + top) * scale).rounded() / scale
        let height = drag == nil ? (length * scale).rounded() / scale : length
        return CGRect(x: x, y: bounds.minY + y, width: wide, height: height)
    }

    /// After each layout pass of the list: the indicator at its place on screen. Nothing while it
    /// is not shown.
    func place() {
        guard isOn, isShown else { return }
        guard let frame = barFrame() else { return hide(animated: false) }
        if bar.frame != frame {
            bar.frame = frame
            bar.layer.cornerRadius = frame.width / 2
        }
        let strip = CGRect(x: frame.midX - Self.reach.width / 2, y: frame.minY - Self.reach.height, width: Self.reach.width,
                           height: frame.height + Self.reach.height * 2)
        if touch.frame != strip { touch.frame = strip }
    }

    // MARK: Showing and going

    /// The list moved: shown while a finger moves it, or its coast, and at its place for this
    /// offset at once (the layout pass that follows places it again).
    func scrolled(byFinger: Bool) {
        guard isOn else { return }
        if byFinger {
            show()
            // It goes a moment after the last move, whatever ends the scroll (`rested` says so
            // where the scroll view reports its rest; not every end of a scroll is reported).
            if drag == nil { fadeLater(after: Self.rest, taking: Self.fade) }
        }
        place()
    }

    /// The list came to rest: the indicator goes a moment later.
    func rested() {
        guard isOn, isShown, drag == nil else { return }
        fadeLater(after: Self.rest, taking: Self.fade)
    }

    /// Shown for a moment (`flashScrollIndicators`). False: the system's indicator is in use.
    func flash() -> Bool {
        guard isOn else { return false }
        show(taking: Self.flashIn)
        if drag == nil { fadeLater(after: Self.flashStay, taking: Self.flashOut) }
        return true
    }

    /// On screen, at once (a scroll) or faded in over `taking` (a flash).
    private func show(taking: TimeInterval = 0) {
        stay()
        guard barFrame() != nil else { return }
        if !isShown {
            isShown = true
            for view in [touch, bar] { view.isHidden = false }
            touch.isUserInteractionEnabled = true
            touch.alpha = 1
            UIView.performWithoutAnimation { place() }
        }
        if taking > 0 {
            guard bar.alpha < 1 else { return }
            // motion: allow crossfade, the Reduce Motion form
            UIView.animate(withDuration: taking, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) { self.bar.alpha = 1 }
        } else if bar.alpha < 1 || bar.layer.animationKeys()?.isEmpty == false {
            // A fade on its way (in or out) ends here.
            bar.layer.removeAllAnimations()
            bar.alpha = 1
        }
    }

    private func stay() {
        guard fadeWaits else { return }
        fadeWaits = false
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(fadeNow), object: nil)
    }

    /// The bar's change of shape and place when a finger takes it or lets it go: eased, or at
    /// once with Reduce Motion on.
    private func placeEased() {
        guard !UIAccessibility.isReduceMotionEnabled else { place(); return }
        UIView.animate(withDuration: 0.15, delay: 0, options: [.beginFromCurrentState]) { self.place() }
    }

    private func fadeLater(after delay: TimeInterval, taking: TimeInterval) {
        stay()
        fadeWaits = true
        fadeTakes = taking
        perform(#selector(fadeNow), with: nil, afterDelay: delay, inModes: [.common])
    }

    @objc private func fadeNow() {
        fadeWaits = false
        guard drag == nil else { return }
        if let list, list.isTracking || list.isDragging || list.isDecelerating {
            // A finger still holds the list, or it coasts: the indicator stays, as the system's does.
            return fadeLater(after: Self.rest, taking: fadeTakes)
        }
        hide(animated: true)
    }

    private func hide(animated: Bool) {
        guard isShown else { return }
        isShown = false
        touch.isUserInteractionEnabled = false
        guard animated else {
            for view in [touch, bar] {
                view.alpha = 0
                view.isHidden = true
            }
            hidden?()
            return
        }
        // motion: allow crossfade, the Reduce Motion form
        UIView.animate(withDuration: fadeTakes, delay: 0, options: [.beginFromCurrentState]) { self.bar.alpha = 0 } completion: { [weak self] _ in
            guard let self, !isShown else { return }
            for view in [touch, bar] { view.isHidden = true }
            hidden?()
        }
    }

    // MARK: A finger on it

    @objc private func pressed(_ press: UILongPressGestureRecognizer) {
        guard isOn, let list, let track = track(), let geometry = geometry?() else { return }
        // On the track: the finger in the list's space, less how far the list is scrolled.
        let y = press.location(in: list).y - list.bounds.minY - track.start
        switch press.state {
        case .began:
            let (top, length) = geometry.bar
            drag = (min(max(y - top, 0), length), top)
            stay()
            // A coast ends under the finger, as it does anywhere on the list.
            cancelConversationScrollMomentum(list)
            // The list's own drag runs beside the hold (`shouldRecognizeSimultaneouslyWith`); it
            // ends here, begun (a finger that caught the coast) or not, so the indicator alone
            // follows this finger.
            list.panGestureRecognizer.isEnabled = false
            list.panGestureRecognizer.isEnabled = true
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            grabbed?()
            placeEased()
        case .changed:
            guard let grab = drag?.grab else { return }
            let pad = ConversationScrollKnobGeometry.pad
            let top = min(max(y - grab, pad), pad + geometry.travel)
            drag = (grab, top)
            seek?(geometry.place(barTop: top))
            place()
        case .ended, .cancelled, .failed:
            guard drag != nil else { return }
            drag = nil
            released?()
            placeEased()
            fadeLater(after: Self.rest, taking: Self.fade)
        default:
            break
        }
    }

    /// A finger at `point` (in the list's space) is the indicator's: it holds it, or it is on it
    /// while it shows.
    func takes(_ point: CGPoint) -> Bool {
        isDragged || (isShown && touch.isUserInteractionEnabled && touch.frame.contains(point))
    }
}

extension ConversationScrollKnob: UIGestureRecognizerDelegate {
    /// A finger that lands on the indicator while the list coasts catches the list, and the list's
    /// drag begins at once; alone it would keep the hold from ever taking the indicator. The hold
    /// runs beside it, and ends it when it takes the indicator (`pressed`).
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other === list?.panGestureRecognizer
    }
}
#endif
