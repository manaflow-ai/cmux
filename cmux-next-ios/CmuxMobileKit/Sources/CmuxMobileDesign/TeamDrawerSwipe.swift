#if os(iOS)
import UIKit

/// The team drawer's rightward swipe at a tab root, over content that takes some rightward drags
/// itself: Chief's conversation, where a drag on a message replies to it, as in Messages
/// (design/gesture-matrix.md, "Team drawer").
///
/// - From the leading edge strip (``EdgeBackSwipe/stripWidth``, UIKit's own edge pan's) the
///   drawer goes first: the content's drags wait for the drawer's pan to fail, so an edge swipe
///   opens Teams even over a message.
/// - Anywhere else the content goes first: the drawer's pan waits for the content's drags to
///   fail, so a drag on a message replies, and a drag on empty space (no content drag begins)
///   opens Teams.
///
/// Both are failure requirements, decided where the finger went down: no timing.
@MainActor
public enum TeamDrawerSwipe {
    /// Who a rightward drag that went down `touchDownX` points from the leading edge of a card
    /// `width` wide goes to first.
    public enum First: Equatable, Sendable {
        /// The drawer: the content's drags wait for it to fail.
        case drawer
        /// The content: the drawer waits for the content's drags to fail.
        case content
    }

    public static func first(touchDownX x: CGFloat, width: CGFloat, rightToLeft: Bool = false) -> First {
        EdgeBackSwipe.leadingDistance(x, width: width, rightToLeft: rightToLeft) <= EdgeBackSwipe.stripWidth ? .drawer : .content
    }
}

/// Content at a tab root whose own recognizers take some rightward drags (Chief's conversation:
/// the reply swipe). The drawer finds it from a recognizer's view up the responder chain and
/// shares the swipe with it by ``TeamDrawerSwipe``'s rule.
@MainActor
public protocol TeamDrawerSwipeSharing: AnyObject {
    /// Whether `recognizer` is one of the content's own rightward drags.
    func takesRightwardDrags(_ recognizer: UIGestureRecognizer) -> Bool
}
#endif
