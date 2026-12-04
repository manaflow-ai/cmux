#if os(iOS)
import SwiftUI

/// The page layer's clip: the zoom's rounded rect, or, while the paged strip shows live pages
/// beside the one on screen, a rect `spread` points wider on each side so they draw there.
struct PageClip: Shape {
    var radius: CGFloat
    var spread: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(radius, spread) }
        set { radius = newValue.first; spread = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        spread > 0 ? Path(rect.insetBy(dx: -spread, dy: 0))
            : Path(roundedRect: rect, cornerRadius: radius, style: .continuous)
    }
}
#endif
