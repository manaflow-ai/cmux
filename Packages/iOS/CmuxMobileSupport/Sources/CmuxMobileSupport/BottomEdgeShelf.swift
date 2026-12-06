#if canImport(UIKit)
public import UIKit

/// The bottom scroll edge's element container for a bar of Liquid Glass (a composer, the terminal's
/// dock): a view that holds no glass, laid behind the bar over the same rect, so the system's edge
/// effect follows the bar as it follows a toolbar while the bar's glass stays out of the container.
///
/// Glass inside a `UIScrollEdgeElementContainerInteraction`'s view takes the scroll edge's own glass
/// style. On iOS 26 that style turns a glass shape taller than about 70 pt into a lighter material
/// with a bright rim on every side, so a composer whose draft grew past three lines drew a border
/// (Aziz, 2026-12-05: "the border is still drawn around the composer bar edges when the text is long
/// enough"; ComposerTallRimUITests). With the container on the bar's own view its fields took that
/// style; behind the bar, as the bar's sibling, they keep the regular glass at every height, as the
/// agent chat's card does.
///
/// UIKit shapes an edge to the elements in its container ("labels, images, glass views, and
/// controls", UIScrollEdgeElementContainerInteraction.h), and an empty bottom container draws no
/// edge on iOS 27.2 (ChatKeyboardDock), so an empty label spanning the shelf stands for the bar. The
/// bar's own controls cannot: they may be hidden (Chief's microphone with voice off) or clear (its
/// send button with no draft).
@available(iOS 26.0, *)
public final class BottomEdgeShelf: UIView {
    private let edge = UIScrollEdgeElementContainerInteraction()

    public init(scrollView: UIScrollView) {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        edge.edge = .bottom
        edge.scrollView = scrollView
        addInteraction(edge)
        let element = Element(frame: bounds)
        // A space: the label draws nothing.
        element.text = " "
        element.isAccessibilityElement = false
        element.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(element)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The scroll view whose bottom edge follows the bar.
    public var scrollView: UIScrollView? { edge.scrollView }

    /// The element: a label with no size of its own, so the shelf never asks the bar for room.
    private final class Element: UILabel {
        override var intrinsicContentSize: CGSize {
            CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric)
        }
    }
}
#endif
