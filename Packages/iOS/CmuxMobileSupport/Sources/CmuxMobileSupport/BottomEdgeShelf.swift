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
///
/// iOS 26 only (``isNeeded``): hosts call ``bottomEdge(following:of:)``, which on iOS 27 makes the bar
/// its own container again.
@available(iOS 26.0, *)
public final class BottomEdgeShelf: UIView {
    /// Whether a bar's glass has to stay out of its bottom scroll edge container: iOS 26 only.
    ///
    /// iOS 27 draws glass in a container as it draws it outside, at every size (ComposerTallRimUITests
    /// passes on the iOS 27.2 simulator with the bar as its own container). There, the shelf's label
    /// as the edge's only element turns New Message's automatic edge hard: the rows under the message
    /// bar were cut off in a line at the shelf's top instead of fading into the bar's glass (iOS 27.2,
    /// light and dark, NewMessageScrollEdgeUITests). So on iOS 27 the bar stays its own container,
    /// as before the shelf.
    public static var isNeeded: Bool {
        if #available(iOS 27.0, *) { return false }
        return true
    }

    /// `scrollView`'s bottom scroll edge follows `bar`. iOS 26: through a new shelf, returned for the
    /// caller to lay behind the bar's glass over the same rect. iOS 27: `bar` is the container itself
    /// (``isNeeded``), replacing a bottom container it had, and nil is returned.
    public static func bottomEdge(following bar: UIView, of scrollView: UIScrollView) -> BottomEdgeShelf? {
        if isNeeded { return BottomEdgeShelf(scrollView: scrollView) }
        for case let old as UIScrollEdgeElementContainerInteraction in bar.interactions where old.edge == .bottom {
            bar.removeInteraction(old)
        }
        let edge = UIScrollEdgeElementContainerInteraction()
        edge.scrollView = scrollView
        edge.edge = .bottom
        bar.addInteraction(edge)
        return nil
    }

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
