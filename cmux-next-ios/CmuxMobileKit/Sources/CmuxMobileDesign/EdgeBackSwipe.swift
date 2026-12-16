#if os(iOS)
import UIKit

/// The back swipe of a pushed full-screen page (a workspace and its tabs): one owner for each
/// touch that starts at the leading edge (design/gesture-matrix.md, "Left edge").
///
/// - The swipe starts only in the strip along the leading edge (`stripWidth`). A rightward drag
///   anywhere else belongs to the page: a terminal app's sideways pan, a code block's scroll, a
///   tab card's close swipe, the tab strip, the Mac's browser or simulator streamed into the tab.
/// - In the strip it wins over the page's own drags: they wait for it to fail
///   (`pageGestureWaits`), and a view that takes raw touches holds them while it decides
///   (`phase(of:from:)`).
/// - A web page with history walks its history from the edge, as Safari does; with none the
///   swipe leaves the page.
///
/// iOS 26 and later drive the edge swipe with `interactiveContentPopGestureRecognizer`, which
/// UIKit lets start anywhere and asks to begin only once the finger has travelled about 30 pt
/// (`contentPopSlop`; imsg-parity.md), so the strip is judged where the finger went down.
@MainActor
public enum EdgeBackSwipe {
    /// The strip along the leading edge where the back swipe starts (UIKit's own edge pan's).
    public static let stripWidth: CGFloat = 20
    /// How far the finger has travelled when the content pop asks to begin (measured: a drag
    /// from x = 1 is asked at x = 31, with no translation yet).
    public static let contentPopSlop: CGFloat = 30

    /// Who takes a touch that went down at the leading edge.
    public enum Owner: Equatable, Sendable {
        /// The back swipe: the page leaves.
        case back
        /// The web page under the finger: its own edge swipe walks its history.
        case pageHistory
        /// The page's own gestures (outside the strip, over a region that keeps its drags,
        /// or nothing to go back to).
        case page
    }

    /// How far `x` is from the leading edge of a page `width` wide.
    public static func leadingDistance(_ x: CGFloat, width: CGFloat, rightToLeft: Bool) -> CGFloat {
        rightToLeft ? width - x : x
    }

    /// Who takes a touch that went down at `x` on a page `width` wide. `excluded`: the touch is
    /// on a region that keeps its horizontal drags (the terminal's key bar,
    /// `NavigationPopExclusion`). `webPageHasHistory` is asked only for a touch in the strip
    /// (it hit-tests): the web page under the finger can go back and swipes through its history.
    public static func owner(touchDownX x: CGFloat, width: CGFloat, rightToLeft: Bool = false, canPop: Bool,
                             excluded: Bool = false, webPageHasHistory: () -> Bool = { false }) -> Owner {
        guard canPop, leadingDistance(x, width: width, rightToLeft: rightToLeft) <= stripWidth, !excluded else { return .page }
        return webPageHasHistory() ? .pageHistory : .back
    }

    /// Whether a back swipe asked to begin at `location` is the one that went down at `touchDown`
    /// and moved toward the trailing edge more than up or down. A pop asked with no touch-down
    /// seen is judged by its place alone: within the strip plus the content pop's slop.
    public static func shouldBegin(touchDown: CGPoint?, location: CGPoint, width: CGFloat, rightToLeft: Bool = false) -> Bool {
        guard let touchDown else {
            return leadingDistance(location.x, width: width, rightToLeft: rightToLeft) <= stripWidth + contentPopSlop
        }
        guard leadingDistance(touchDown.x, width: width, rightToLeft: rightToLeft) <= stripWidth else { return false }
        let across = rightToLeft ? touchDown.x - location.x : location.x - touchDown.x
        let along = abs(location.y - touchDown.y)
        // Not moved yet (UIKit asked at once): the strip decides.
        if across == 0, along == 0 { return true }
        return across > along
    }

    /// Whether the page's recognizer `other` waits for the back swipe to fail, for a touch the
    /// back swipe tracks: the page's drags (pans, scroll views, swipes) inside `page`, never the
    /// back swipe's own recognizers, and never taps or long presses (a press in the strip still
    /// works; it ends before or without a swipe).
    public static func pageGestureWaits(_ other: UIGestureRecognizer, page: UIView?, pops: [UIGestureRecognizer]) -> Bool {
        guard let page, let view = other.view, !pops.contains(where: { $0 === other }) else { return false }
        guard other is UIPanGestureRecognizer || other is UISwipeGestureRecognizer else { return false }
        return view.isDescendant(of: page)
    }

    /// What the back swipe does with a touch, for a view that takes raw touches (the simulator
    /// streamed into a tab): it holds a touch the back swipe is deciding about, sends it on once
    /// the swipe let it go, and drops it when the swipe took it.
    public enum Phase: Equatable, Sendable {
        /// No back swipe tracks the touch: it is the view's.
        case untracked
        /// A back swipe tracks it and has not begun or failed yet.
        case deciding
        /// The back swipe took it (the view's touches are cancelled next).
        case took
    }

    /// The phase of `touch` for the back swipes of the navigation controller over `view`. A touch
    /// that went down outside the strip (`down`, in `view`) is the view's at once, whatever UIKit
    /// lists as tracking it.
    public static func phase(of touch: UITouch, down: CGPoint, from view: UIView) -> Phase {
        guard let window = view.window else { return .untracked }
        let start = view.convert(down, to: window)
        let rightToLeft = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        guard leadingDistance(start.x, width: window.bounds.width, rightToLeft: rightToLeft) <= stripWidth else { return .untracked }
        var responder: UIResponder? = view
        while let current = responder, !(current is UINavigationController) { responder = current.next }
        guard let navigation = responder as? UINavigationController else { return .untracked }
        var pops: [UIGestureRecognizer] = []
        if navigation.viewControllers.count > 1 {
            if let pop = navigation.interactivePopGestureRecognizer { pops.append(pop) }
            if #available(iOS 26.0, *), let content = navigation.interactiveContentPopGestureRecognizer { pops.append(content) }
        } else if let root = rootPop(of: navigation) {
            // A kept page is its own stack's root: its back swipe is its own recognizer.
            pops.append(root)
        } else {
            return .untracked
        }
        let tracking = touch.gestureRecognizers ?? []
        return phase(pops.filter { pop in tracking.contains { $0 === pop } }.map(\.state))
    }

    private struct RootPop { weak var navigation: UINavigationController?; weak var recognizer: UIGestureRecognizer? }
    private static var rootPops: [RootPop] = []

    /// The back swipe of a page that is its navigation's root (a workspace page kept built over the
    /// list, `KeptBackSwipe`): judged here as a pushed page's pops are.
    public static func registerRootPop(_ recognizer: UIGestureRecognizer, for navigation: UINavigationController) {
        rootPops.removeAll { $0.navigation == nil || $0.recognizer == nil || $0.navigation === navigation }
        rootPops.append(RootPop(navigation: navigation, recognizer: recognizer))
    }

    public static func rootPop(of navigation: UINavigationController) -> UIGestureRecognizer? {
        rootPops.first { $0.navigation === navigation }?.recognizer
    }

    /// The phase for the states of the back swipes that track a touch.
    public static func phase(_ states: [UIGestureRecognizer.State]) -> Phase {
        if states.contains(where: { $0 == .began || $0 == .changed || $0 == .ended }) { return .took }
        if states.contains(.possible) { return .deciding }
        return .untracked
    }
}
#endif
