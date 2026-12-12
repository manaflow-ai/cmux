#if os(iOS)
import SwiftUI

/// The page layer's clip: the zoom's rounded rect, or, while the paged strip shows live pages
/// beside the one on screen, a rect `spread` points wider on each side so they draw there. Its
/// leading corners are `leadingRadius` (`ZoomPresentation.leadingRadius`: square where the page
/// meets a column beside it).
struct PageClip: Shape {
    var radius: CGFloat
    var leadingRadius: CGFloat
    var spread: CGFloat

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(radius, AnimatablePair(leadingRadius, spread)) }
        set { radius = newValue.first; leadingRadius = newValue.second.first; spread = newValue.second.second }
    }

    func path(in rect: CGRect) -> Path {
        if spread > 0 { return Path(rect.insetBy(dx: -spread, dy: 0)) }
        guard leadingRadius != radius else { return Path(roundedRect: rect, cornerRadius: radius, style: .continuous) }
        return UnevenRoundedRectangle(cornerRadii: RectangleCornerRadii(topLeading: leadingRadius, bottomLeading: leadingRadius,
                                                                        bottomTrailing: radius, topTrailing: radius),
                                      style: .continuous).path(in: rect)
    }
}
#endif
