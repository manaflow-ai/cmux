#if os(iOS)
import OSLog
import SwiftUI
import UIKit

/// The page swipe's decisions, for a trace of quick swipes (`log stream --level debug`, category tabs.paging).
let pagingLog = Logger(subsystem: "dev.cmux.mobile", category: "tabs.paging")

/// What the tabs screen does with a page swipe (`ContentPaging`).
@MainActor
struct ContentPagingHandlers {
    /// A finger went down at `point` (the tabs screen's coordinates) on `touch`: may it start a page
    /// swipe? Asked once per touch, before it moves.
    var allows: (_ point: CGPoint, _ touch: UITouch) -> Bool = { _, _ in false }
    /// The drag became a page swipe (still asked as it begins: the screen may have changed since
    /// the touch went down).
    var canBegin: () -> Bool = { false }
    /// The finger moved: its travel from where it went down (points, negative toward the
    /// leading edge).
    var changed: (_ translation: CGFloat) -> Void = { _ in }
    /// The finger lifted, moving at `velocity` points per second.
    var ended: (_ translation: CGFloat, _ velocity: CGFloat) -> Void = { _, _ in }
    /// The system took the touch (an alert, the app leaving): the page springs back.
    var cancelled: () -> Void = {}
    /// A finger went down at `point` on `touch`: may holding it there start a scrub along the
    /// bottom bar (`BarNavigator.Style.scrub`)? Asked once per touch.
    var holdAllows: (_ point: CGPoint, _ touch: UITouch) -> Bool = { _, _ in false }
    /// The held finger: `.began` once held still long enough, `.changed` as it slides (its travel
    /// from where the hold began, points), `.ended` when it lifts, `.cancelled` when the system took it.
    var held: (_ phase: HoldPhase, _ translation: CGFloat) -> Void = { _, _ in }

    /// A page swipe's landing runs and the next swipe catches it (`PageSettle`): the page is in
    /// motion under the finger, so a scroll view on it does not keep the drag (as an outer paging
    /// scroll view catches a flick over an inner one while it decelerates).
    var catching: () -> Bool = { false }
    /// The pan went onto the screen's view controller's view (nil: off it).
    var attached: (_ anchor: UIView?) -> Void = { _ in }

    enum HoldPhase { case began, changed, ended, cancelled }
}

/// The page swipe's pan: a UIKit recognizer on the screen's view controller's view, so it sees
/// every touch on the page, whatever draws it (a terminal's UIKit views, a chat's collection view,
/// SwiftUI), and sits above their own recognizers in the order UIKit asks them. It decides who
/// owns each touch in UIKit's own terms (`ContentPaging`): a scroll view that can still scroll that
/// way, or a pan of the page's own that takes the drag, goes first; text being edited and a press
/// held still keep their touch; the screen (`ContentPagingHandlers.allows`) rules out the edge,
/// the bar and what the client keeps.
///
/// It is placed as the screen's background: its own view takes no touches and only marks where
/// the screen is.
struct ContentPagingInstaller: UIViewRepresentable {
    var handlers: ContentPagingHandlers

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.pager = context.coordinator
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ view: AnchorView, context: Context) {
        context.coordinator.handlers = handlers
    }

    static func dismantleUIView(_ view: AnchorView, coordinator: ContentPager) {
        coordinator.detach()
    }

    func makeCoordinator() -> ContentPager { ContentPager(handlers: handlers) }

    /// Marks the tabs screen's rect; installs the pan on its view controller's view.
    final class AnchorView: UIView {
        weak var pager: ContentPager?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            pager?.attach(to: self)
        }

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
    }
}

@MainActor
final class ContentPager: NSObject, UIGestureRecognizerDelegate {
    var handlers: ContentPagingHandlers
    private let pan = UIPanGestureRecognizer()
    /// Holding the bottom bar still, then sliding: a scrub through the tabs (`BarNavigator`).
    private let hold = UILongPressGestureRecognizer()
    private var holdStart: CGPoint = .zero
    private weak var anchor: UIView?
    /// The touch the pan is deciding about: the touch, the view under it and when it went down.
    private weak var trackedTouch: UITouch?
    private weak var touchedView: UIView?
    private var touchDownTime: TimeInterval?

    init(handlers: ContentPagingHandlers) {
        self.handlers = handlers
        super.init()
        pan.addTarget(self, action: #selector(panned(_:)))
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        pan.name = ContentPager.name
        hold.addTarget(self, action: #selector(holding(_:)))
        hold.delegate = self
        hold.minimumPressDuration = BarNavigator.holdDuration
        // Held still: a finger that moves this far first was a swipe or a scroll, not a hold.
        hold.allowableMovement = 8
        hold.name = ContentPager.holdName
    }

    static let holdName = "tabs.barScrub"

    /// The recognizer's name, for the gesture probes and the page's own delegates.
    static let name = "tabs.contentPaging"

    func attach(to anchor: UIView) {
        self.anchor = anchor
        guard anchor.window != nil, let host = Self.host(of: anchor) else {
            detach()
            return
        }
        guard pan.view !== host else { return }
        pan.view?.removeGestureRecognizer(pan)
        hold.view?.removeGestureRecognizer(hold)
        host.addGestureRecognizer(pan)
        host.addGestureRecognizer(hold)
        handlers.attached(anchor)
    }

    func detach() {
        pan.view?.removeGestureRecognizer(pan)
        hold.view?.removeGestureRecognizer(hold)
    }

    /// The view of the view controller that shows the screen: an ancestor of every page view.
    private static func host(of view: UIView) -> UIView? {
        var responder: UIResponder? = view.next
        while let current = responder {
            if let controller = current as? UIViewController, let root = controller.view, view.isDescendant(of: root) { return root }
            responder = current.next
        }
        return view.window
    }

    // MARK: Delegate

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if recognizer === hold {
            guard let anchor, anchor.window != nil else { return false }
            let point = touch.location(in: anchor)
            // Text keeps its own hold (the caret's loupe, a selection), as it keeps its drags.
            return anchor.bounds.contains(point) && !Self.isText(touch.view) && handlers.holdAllows(point, touch)
        }
        guard recognizer === pan, let anchor, anchor.window != nil else { return false }
        let point = touch.location(in: anchor)
        guard anchor.bounds.contains(point), !Self.editsText(touch.view), handlers.allows(point, touch) else {
            pagingLog.debug("receive refused at \(Int(point.x)),\(Int(point.y))")
            return false
        }
        trackedTouch = touch
        touchedView = touch.view
        touchDownTime = touch.timestamp
        return true
    }

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        // The hold was allowed when its touch went down (`shouldReceive`).
        if recognizer === hold { return true }
        guard recognizer === pan, let anchor else { return true }
        let moved = pan.translation(in: anchor)
        let motion = moved == .zero ? pan.velocity(in: anchor) : moved
        guard ContentPaging.isSideways(dx: motion.x, dy: motion.y) else {
            pagingLog.debug("begin refused: not sideways \(Int(motion.x)),\(Int(motion.y))")
            return false
        }
        // Measured between the touch's own events (its timestamp is its latest move's), not on the
        // clock now: a main thread that fell behind would otherwise make a quick swipe a press.
        if let down = touchDownTime,
           ContentPaging.wasPress(held: (trackedTouch?.timestamp ?? ProcessInfo.processInfo.systemUptime) - down) {
            pagingLog.debug("begin refused: a press")
            return false
        }
        // A scroll view under the finger that can still scroll this way keeps the drag.
        if !handlers.catching(), Self.scrollerKeeps(from: touchedView, upTo: pan.view, translation: motion.x) {
            pagingLog.debug("begin refused: a scroll view keeps it")
            return false
        }
        let begins = handlers.canBegin()
        pagingLog.debug("begin \(begins ? "ok" : "refused by the screen")")
        return begins
    }

    /// A horizontal scroll view under the finger (one that overflows, or bounces sideways) waits
    /// for the page swipe to fail: at its edge, or with nothing to scroll, the page swipe takes the
    /// drag; where it can scroll, the swipe fails at once (`gestureRecognizerShouldBegin`) and the
    /// scroll view has it.
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        guard recognizer === pan else { return false }
        return Self.scrollerWaits(other, touchedView: touchedView, host: pan.view)
    }

    /// Whether `other` is the pan of a scroll view under the finger that scrolls sideways, so it
    /// waits for the page swipe to fail (`gestureRecognizer(_:shouldBeRequiredToFailBy:)`).
    static func scrollerWaits(_ other: UIGestureRecognizer, touchedView: UIView?, host: UIView?) -> Bool {
        guard let scroll = scrollView(panning: other) else { return false }
        return isAncestor(scroll, of: touchedView, below: host) && scrollsSideways(scroll)
    }

    /// A UIKit pan of the page's own under the finger (a wide terminal app's sideways pan, a
    /// selection handle, a full-screen app's scroll) decides first: the page swipe waits for it to
    /// fail. They decide on the same first movement, so the swipe starts no later. Not a scroll
    /// view's own pan (judged by where it can scroll, above) nor SwiftUI's gesture recognizers
    /// (a `simultaneousGesture` drag never fails while the finger is down).
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
        guard recognizer === pan, other !== pan else { return false }
        return Self.waits(for: other, touchedView: touchedView, host: pan.view, fingers: pan.maximumNumberOfTouches)
    }

    /// Whether the page swipe, `fingers` at most, waits for `other` to fail
    /// (`gestureRecognizer(_:shouldRequireFailureOf:)`). Not for a pan that needs more fingers than
    /// the swipe has (UITextView's two-finger text selection pan): it can never take the swipe's
    /// drag, and it stays undecided until the finger lifts, so the swipe waiting for it began only
    /// then and a swipe on a terminal's composer never moved the page (T122). Not for a scroll
    /// view's own pan either, wherever it sits (`scrollView(panning:)`).
    static func waits(for other: UIGestureRecognizer, touchedView: UIView?, host: UIView?, fingers: Int) -> Bool {
        guard let otherPan = other as? UIPanGestureRecognizer, other.isEnabled, let view = other.view else { return false }
        guard otherPan.minimumNumberOfTouches <= fingers, scrollView(panning: other) == nil else { return false }
        guard !String(reflecting: type(of: other)).hasPrefix("SwiftUI.") else { return false }
        return isAncestor(view, of: touchedView, below: host)
    }

    /// The scroll view whose own pan `recognizer` is: on the scroll view, or on a view around it (a
    /// SwiftUI scroll view's pan sits on its hosting view; under a terminal's composer the page
    /// swipe waited for two such pans to fail, which they did not do while the finger was down).
    static func scrollView(panning recognizer: UIGestureRecognizer) -> UIScrollView? {
        if let scroll = recognizer.view as? UIScrollView, scroll.panGestureRecognizer === recognizer { return scroll }
        if let scroll = recognizer.delegate as? UIScrollView, scroll.panGestureRecognizer === recognizer { return scroll }
        return nil
    }

    // MARK: Moves

    @objc private func holding(_ recognizer: UILongPressGestureRecognizer) {
        guard let anchor else { return }
        let point = recognizer.location(in: anchor)
        switch recognizer.state {
        case .began:
            holdStart = point
            handlers.held(.began, 0)
        case .changed:
            handlers.held(.changed, point.x - holdStart.x)
        case .ended:
            handlers.held(.ended, point.x - holdStart.x)
        case .cancelled, .failed:
            handlers.held(.cancelled, 0)
        default:
            break
        }
    }

    @objc private func panned(_ recognizer: UIPanGestureRecognizer) {
        guard let anchor else { return }
        let translation = recognizer.translation(in: anchor).x
        if recognizer.state != .changed {
            pagingLog.debug("pan state \(recognizer.state.rawValue) dx \(Int(translation)) v \(Int(recognizer.velocity(in: anchor).x))")
        }
        switch recognizer.state {
        case .began, .changed:
            handlers.changed(translation)
        case .ended:
            handlers.ended(translation, recognizer.velocity(in: anchor).x)
        case .cancelled, .failed:
            handlers.cancelled()
        default:
            break
        }
        if recognizer.state == .ended || recognizer.state == .cancelled || recognizer.state == .failed {
            trackedTouch = nil
            touchedView = nil
            touchDownTime = nil
        }
    }

    // MARK: The views under the finger

    /// `view` is `ancestor` or inside it, and `ancestor` is inside `host` (or is under no host).
    private static func isAncestor(_ ancestor: UIView, of view: UIView?, below host: UIView?) -> Bool {
        guard let view, view.isDescendant(of: ancestor) else { return false }
        return host.map { ancestor !== $0 && ancestor.isDescendant(of: $0) } ?? true
    }

    /// Any text view or field under the finger, edited or not: a hold there is the text's (it
    /// starts editing, places the caret, selects a word).
    static func isText(_ view: UIView?) -> Bool {
        var current = view
        while let candidate = current {
            if candidate is UITextField || candidate is UITextView { return true }
            current = candidate.superview
        }
        return false
    }

    /// Text being edited, or a single-line field (it scrolls its own text sideways), keeps its touch:
    /// a caret or selection drag, a long draft's scroll.
    static func editsText(_ view: UIView?) -> Bool {
        var current = view
        while let candidate = current {
            if candidate is UITextField { return true }
            if let text = candidate as? UITextView, text.isFirstResponder { return true }
            current = candidate.superview
        }
        return false
    }

    /// A scroll view that takes sideways drags: wider than its frame, or bouncing sideways.
    private static func scrollsSideways(_ scroll: UIScrollView) -> Bool {
        guard scroll.isScrollEnabled, scroll.panGestureRecognizer.isEnabled else { return false }
        return scroll.alwaysBounceHorizontal || horizontalRange(scroll) != nil
    }

    /// The content offsets a scroll view can scroll between sideways; nil when its content fits.
    private static func horizontalRange(_ scroll: UIScrollView) -> ClosedRange<CGFloat>? {
        let inset = scroll.adjustedContentInset
        let minOffset = -inset.left
        let maxOffset = scroll.contentSize.width + inset.right - scroll.bounds.width
        return maxOffset > minOffset + 0.5 ? minOffset...maxOffset : nil
    }

    /// A scroll view between the finger's view and the host can still scroll the way the finger
    /// moves.
    private static func scrollerKeeps(from view: UIView?, upTo host: UIView?, translation: CGFloat) -> Bool {
        var current = view
        while let candidate = current, candidate !== host {
            if let scroll = candidate as? UIScrollView, scroll.isScrollEnabled, scroll.panGestureRecognizer.isEnabled,
               let range = horizontalRange(scroll),
               ContentPaging.scrollerKeeps(offset: scroll.contentOffset.x, minOffset: range.lowerBound, maxOffset: range.upperBound,
                                           translation: translation) {
                return true
            }
            current = candidate.superview
        }
        return false
    }
}
#endif
