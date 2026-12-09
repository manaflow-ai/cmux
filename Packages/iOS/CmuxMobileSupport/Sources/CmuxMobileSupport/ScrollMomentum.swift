#if canImport(UIKit)
public import UIKit

/// Stops a user drag or UIKit deceleration before a programmatic scroll begins.
/// Every transcript surface uses the same stop so a jump cannot fight a flick.
public struct ScrollMomentum {
    public init() {}
    @MainActor @discardableResult
    public static func halt(_ scrollView: UIScrollView) -> Bool {
        var moving = false
        if scrollView.isTracking || scrollView.isDragging {
            scrollView.panGestureRecognizer.isEnabled = false
            scrollView.panGestureRecognizer.isEnabled = true
            moving = true
        }
        if scrollView.isDecelerating {
            scrollView.setContentOffset(scrollView.contentOffset, animated: false)
            moving = true
        }
        return moving
    }
}
#endif
