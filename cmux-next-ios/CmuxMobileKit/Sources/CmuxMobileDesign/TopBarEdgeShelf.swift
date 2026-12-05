#if os(iOS)
import UIKit

/// The strip of a page under a top bar that another layer draws (TabsKit's bar over a workspace tab's
/// agent chat, terminal or web page): the container of the page's top scroll edge
/// (`UIScrollEdgeElementContainerInteraction`), so the system's edge effect covers the bar.
///
/// UIKit shapes a scroll edge effect to the elements in the container: "Any descendants of this view
/// that should affect the shape of the edge effect, such as labels, images, glass views, and controls,
/// will automatically do so" (UIScrollEdgeElementContainerInteraction.h). TabsKit's bar is SwiftUI glass
/// in its own layer, not in the page's views, so the container has none of its own. Empty (or holding a
/// plain view or an empty control), iOS 27.2 gives the edge only the status bar's height and its fade
/// (an effect view 102 pt tall on an iPhone 17 Pro Max), which ends above the bar's row (64-112 pt):
/// the page passed sharp behind Back, the title and Tabs (Aziz, 2026-12-04: "ensure that all tabs that
/// have a scroll have a scroll edge effect at the top toolbar. I'm noticing that it's not present in
/// places like the GUI agent tab"). One element spanning the strip, an empty label, stands for the
/// bar's controls: the edge then covers the strip and fades out below it, as under a navigation bar.
///
/// iOS 26 keeps the container empty: its pages draw their own fade under the bar there (the fleet's
/// simulators run iOS 27.2, so an element on iOS 26 is unverified).
public final class TopBarEdgeShelf: UIView {
    private let edge = UIScrollEdgeElementContainerInteraction()

    public init(scrollView: UIScrollView? = nil) {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        edge.scrollView = scrollView
        edge.edge = .top
        addInteraction(edge)
        if #available(iOS 27, *) {
            let element = UILabel(frame: bounds)
            // A space: the label draws nothing.
            element.text = " "
            element.isAccessibilityElement = false
            element.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(element)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The scroll view whose top edge this strip shapes.
    public var scrollView: UIScrollView? {
        get { edge.scrollView }
        set { edge.scrollView = newValue }
    }
}
#endif
