#if os(iOS)
import UIKit

/// The strip of a page under a top bar that another layer draws (TabsKit's bar over a workspace tab's
/// agent chat, terminal or web page): the container of the page's top scroll edge
/// (`UIScrollEdgeElementContainerInteraction`), so the system's edge effect covers the bar as it
/// covers a navigation bar.
///
/// UIKit shapes a scroll edge effect to the elements in the container: "Any descendants of this view
/// that should affect the shape of the edge effect, such as labels, images, glass views, and controls,
/// will automatically do so" (UIScrollEdgeElementContainerInteraction.h). TabsKit's bar is SwiftUI glass
/// in its own layer, not in the page's views, so the container had none, and on iOS 27.2 the edge got
/// only the status bar's height (an effect view 102 pt tall on an iPhone 17 Pro Max, the bar's row is
/// 64-112 pt): the page passed sharp behind Back, the title and Tabs (Aziz, 2026-12-04: "ensure that all
/// tabs that have a scroll have a scroll edge effect at the top toolbar. I'm noticing that it's not
/// present in places like the GUI agent tab").
///
/// Two parts, both what a navigation bar with a title gets (Settings, Workspaces):
/// - an element spanning the strip, an empty label, stands for the bar's controls and the tab titles it
///   shows outside glass, so the edge covers the strip;
/// - the automatic style (`UIScrollEdgeEffect.Style.automatic`). The pages had asked for `.soft`, whose
///   fade under this strip ends about halfway down the bar's row. Apple's guidance: "Prefer the automatic
///   scroll edge effect style ... This style provides a more opaque visual separation for top toolbars
///   that contain a large number of controls, text that appears outside of Liquid Glass controls, and
///   pinned table headers" (HIG, Scroll views); for custom bars, "create a
///   ScrollEdgeElementContainerInteraction, assign the contentScrollView and the edge, then add it to the
///   buttonsContainerView" (WWDC25, Build a UIKit app with the new design).
///
/// iOS 26 keeps the container empty and the page's own style: its pages draw their own fade under the
/// bar there (the fleet's simulators run iOS 27.2, so this shape on iOS 26 is unverified).
public final class TopBarEdgeShelf: UIView {
    private let edge = UIScrollEdgeElementContainerInteraction()

    public init(scrollView: UIScrollView? = nil) {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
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
        self.scrollView = scrollView
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The scroll view whose top edge this strip shapes. On iOS 27 its top edge takes the automatic
    /// style when it is set (after the page's own setup, which asks for `.soft` for iOS 26).
    public var scrollView: UIScrollView? {
        get { edge.scrollView }
        set {
            edge.scrollView = newValue
            if #available(iOS 27, *) { newValue?.topEdgeEffect.style = .automatic }
        }
    }
}
#endif
