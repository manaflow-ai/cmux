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
/// The pan starts only for a pull that is mostly down, and not when the touch is in a text view that can
/// still scroll its own overflowing text down or that holds a selection (its handles drag with the finger).
@MainActor
public final class MobileComposerPull: NSObject {
    /// The scroll view whose pan drives UIKit's interactive dismissal; its `isTracking` is true while a
    /// finger pulls the bar, and its pan's `location(in:)` is the finger.
    public let driver: UIScrollView
    /// The bar's pan (`driver.panGestureRecognizer`).
    public var pan: UIPanGestureRecognizer { driver.panGestureRecognizer }
    /// Called with true when a pull starts, false when the finger lets go.
    public var onDragging: ((Bool) -> Void)?
    /// A finger is pulling the bar right now.
    public var isPulling: Bool { pan.state == .began || pan.state == .changed }

    public init(bar: UIView) {
        let driver = PullDriverScrollView(frame: bar.bounds)
        self.driver = driver
        super.init()
        driver.bar = bar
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
        bar.insertSubview(driver, at: 0)
        bar.addGestureRecognizer(driver.panGestureRecognizer)
        driver.panGestureRecognizer.addTarget(self, action: #selector(panned(_:)))
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began: onDragging?(true)
        case .ended, .cancelled, .failed: onDragging?(false)
        default: break
        }
    }
}

private final class PullDriverScrollView: UIScrollView {
    weak var bar: UIView?

    override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard recognizer === panGestureRecognizer else { return super.gestureRecognizerShouldBegin(recognizer) }
        guard let bar, let pan = recognizer as? UIPanGestureRecognizer else { return false }
        let velocity = pan.velocity(in: bar)
        let translation = pan.translation(in: bar)
        let down = velocity.y != 0 || velocity.x != 0 ? velocity : CGPoint(x: translation.x, y: translation.y)
        // Mostly down: a sideways or upward move stays the bar's own (a caret, a button).
        guard down.y > 0, down.y > abs(down.x) * 1.2 else { return false }
        var view = bar.hitTest(pan.location(in: bar), with: nil)
        while let current = view, current !== bar {
            if let text = current as? UITextView {
                if text.selectedRange.length > 0 { return false }
                if text.isScrollEnabled, text.contentOffset.y > -text.adjustedContentInset.top + 0.5 { return false }
            }
            view = current.superview
        }
        return super.gestureRecognizerShouldBegin(recognizer)
    }
}
#endif
