#if canImport(UIKit)
public import UIKit

/// A pull down on a composer bar takes the keyboard with the finger, as a pull on the transcript does.
///
/// UIKit moves the keyboard under a finger only for a scroll view's pan whose `keyboardDismissMode` is
/// `.interactive`: the keyboard's top edge follows the finger (plus the keyboard layout guide's
/// `keyboardDismissPadding`) frame by frame, goes on with the finger's speed when it lets go, and comes back up
/// when it lets go without a flick partway down. A composer bar is not a scroll view, so a pull on it used to
/// end in a swipe that hid the keyboard on its own curve from wherever the finger was: nothing followed the
/// finger, a pull could not be called off, and the bar stood still for the frames between the finger leaving
/// it and the keyboard's own animation starting (Chief, 2026-12-15; the agent chat; the terminal had no pull
/// at all).
///
/// This gives the bar that scroll view's pan: an empty scroll view (`driver`) that takes no touches of its
/// own and draws nothing, whose pan recognizer is moved onto the bar (a scroll view's pan recognizer may
/// live on another view, WWDC 2014 "Advanced Scrollviews and Touch Handling Techniques"). UIKit then runs
/// its own interactive dismissal for a pull that starts anywhere on the bar. Hand `driver` to whatever
/// follows interactive dismissals (`MobileKeyboardDock.trackInteractiveDismissal(of:)`) so the bar rides the
/// keyboard through the drag, its release and a cancel.
///
/// The pan starts only over a docked keyboard, for a pull that is mostly down, and not when the finger
/// touched down in a text view that can still scroll its own overflowing text down or that holds a selection
/// (its handles drag with the finger). For the pull, the keyboard layout guide's `keyboardDismissPadding`
/// is the finger's distance from the keyboard's top edge where the pan begins, so the keyboard keeps that
/// distance below the finger from its first point on (no step for the pan's slop, as a scroll view starts
/// a drag); the screen's own padding comes back when the finger lets go.
@MainActor
public final class MobileComposerPull: NSObject {
    /// The scroll view whose pan drives UIKit's interactive dismissal.
    public let driver: UIScrollView
    /// The bar's pan (`driver.panGestureRecognizer`); its `location(in:)` is the finger.
    public var pan: UIPanGestureRecognizer { driver.panGestureRecognizer }
    /// Called with true when a pull starts, false when the finger lets go.
    public var onDragging: ((Bool) -> Void)?
    /// A pull holds the keyboard right now: from the moment its pan may begin until the finger lets go (or,
    /// for a pan that never begins, the next turn of the main queue).
    /// Owners that size `keyboardDismissPadding` for transcript drags skip that while this is true.
    public private(set) var isPulling = false
    /// The pull that holds the keyboard now, if any (the keyboard-pin trace reads it).
    public private(set) static weak var active: MobileComposerPull?

    /// Where UIKit draws the keyboard's top edge during this pull, in window points: the finger plus the
    /// dismiss padding, never below the window. Nil when no pull holds the keyboard. On iOS 27 neither the
    /// keyboard's placeholder view nor the keyboard layout guide moves during an interactive dismissal
    /// (cmux-next-ios/verify/keyboard-pin.md), so this is the reading of the keyboard a check can use.
    public var keyboardTopUnderFinger: CGFloat? {
        guard isPulling, pan.state == .began || pan.state == .changed,
              let window = driver.window, let guide = paddingView?.keyboardLayoutGuide else { return nil }
        return min(pan.location(in: window).y + guide.keyboardDismissPadding, window.bounds.maxY)
    }

    /// The view whose keyboard layout guide's `keyboardDismissPadding` UIKit's dismissal reads (the
    /// screen's root view, where the owner sets it for transcript drags).
    private weak var paddingView: UIView?
    private var savedPadding: CGFloat = 0

    /// - Parameters:
    ///   - bar: the composer bar (or its container) a pull starts on.
    ///   - paddingView: the view whose `keyboardLayoutGuide.keyboardDismissPadding` the screen sets.
    public init(bar: UIView, paddingView: UIView) {
        // Host the invisible driver in `paddingView` (always a plain UIView) rather than `bar`:
        // callers such as `TerminalViewController` pass a `UIHostingController.view` as `bar`, and
        // UIKit warns when a subview is inserted directly into a `UIHostingController.view`. Its
        // pan recognizer still lives on `bar`, so downward pulls on the bar drive interactive dismissal.
        let driver = PullDriverScrollView(frame: paddingView.bounds)
        self.driver = driver
        self.paddingView = paddingView
        super.init()
        driver.bar = bar
        driver.pull = self
        driver.keyboardDismissMode = .interactive
        driver.alwaysBounceVertical = true
        driver.scrollsToTop = false
        driver.showsVerticalScrollIndicator = false
        driver.showsHorizontalScrollIndicator = false
        driver.contentInsetAdjustmentBehavior = .never
        driver.isAccessibilityElement = false
        driver.accessibilityElementsHidden = true
        // Takes no touch of its own: only the pan, which lives on the bar.
        driver.isUserInteractionEnabled = false
        driver.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        paddingView.insertSubview(driver, at: 0)
        bar.addGestureRecognizer(driver.panGestureRecognizer)
        driver.panGestureRecognizer.cancelsTouchesInView = false
        driver.panGestureRecognizer.delaysTouchesBegan = false
        driver.panGestureRecognizer.delaysTouchesEnded = false
        driver.panGestureRecognizer.addTarget(self, action: #selector(panned(_:)))
    }

    /// The pull may begin with the finger at `finger` (window points) over a keyboard whose top edge is at
    /// `keyboardTop`: UIKit puts the keyboard's top edge at the finger plus the dismiss padding, so the
    /// padding becomes the distance it has now. The keyboard then moves with the finger from its first
    /// point, with no jump onto the finger and no stretch before it moves.
    fileprivate func begins(finger: CGFloat, keyboardTop: CGFloat) {
        guard let guide = paddingView?.keyboardLayoutGuide else { return }
        if !isPulling { savedPadding = guide.keyboardDismissPadding }
        isPulling = true
        Self.active = self
        guide.keyboardDismissPadding = max(0, keyboardTop - finger)
        // The padding has to be in place before UIKit's own `.began` handling, so it is set here, in
        // `gestureRecognizerShouldBegin`. A pan another recognizer or the bar refuses after this never begins
        // and sends no action: the next turn of the main queue undoes the pull then.
        // main-async-allow: UIKit sends no action for a pan that fails before `.began`; its state is settled one turn on.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isPulling, self.pan.state == .possible || self.pan.state == .failed else { return }
            self.endPull()
        }
    }

    private func endPull() {
        guard isPulling else { return }
        isPulling = false
        if Self.active === self { Self.active = nil }
        paddingView?.keyboardLayoutGuide.keyboardDismissPadding = savedPadding
        onDragging?(false)
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began: onDragging?(true)
        case .ended, .cancelled, .failed:
            endPull()
        default: break
        }
    }
}

private final class PullDriverScrollView: UIScrollView, UIGestureRecognizerDelegate {
    weak var bar: UIView?
    weak var pull: MobileComposerPull?

    /// A long draft already at its top has nothing left to scroll down to, so a downward swipe on
    /// it belongs to the interactive keyboard dismissal (`gestureRecognizerShouldBegin` returns
    /// true there, and false whenever the draft can still scroll down or the drag is upward or
    /// sideways). Making a descendant text view's pan require this pan to fail prevents the text
    /// view from winning the gesture to rubber-band at its top edge while still letting it scroll
    /// immediately whenever `gestureRecognizerShouldBegin` returns false.
    @objc func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === panGestureRecognizer, let bar else { return false }
        guard let text = otherGestureRecognizer.view as? UITextView,
              otherGestureRecognizer === text.panGestureRecognizer,
              text.isDescendant(of: bar) else { return false }
        return true
    }

    override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard recognizer === panGestureRecognizer else { return super.gestureRecognizerShouldBegin(recognizer) }
        guard let bar, let window = bar.window, let pan = recognizer as? UIPanGestureRecognizer else { return false }
        // Only over a docked keyboard: with none there is nothing to pull, and the bar keeps its touches.
        guard let keyboardTop = MobileKeyboardProbe().drawnTop(in: window), keyboardTop < window.bounds.maxY - 1 else { return false }
        let velocity = pan.velocity(in: bar)
        let translation = pan.translation(in: bar)
        let down = velocity.y != 0 || velocity.x != 0 ? velocity : CGPoint(x: translation.x, y: translation.y)
        // Mostly down: a sideways or upward move stays the bar's own (a caret, a button).
        guard down.y > 0, down.y > abs(down.x) * 1.2 else { return false }
        // Where the finger touched down: the pan begins some points later, maybe off the text view.
        let location = pan.location(in: bar)
        let touchDown = CGPoint(x: location.x - translation.x, y: location.y - translation.y)
        var view = bar.hitTest(touchDown, with: nil)
        while let current = view, current !== bar {
            if let text = current as? UITextView {
                if text.selectedRange.length > 0 { return false }
                if text.isScrollEnabled, text.contentOffset.y > -text.adjustedContentInset.top + 0.5 { return false }
            }
            view = current.superview
        }
        guard super.gestureRecognizerShouldBegin(recognizer) else { return false }
        pull?.begins(finger: bar.convert(location, to: window).y, keyboardTop: keyboardTop)
        return true
    }
}
#endif
