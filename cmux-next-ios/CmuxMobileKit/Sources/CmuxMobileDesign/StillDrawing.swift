#if os(iOS)
import SwiftUI

/// A view drawn as a picture rather than live: `ImageRenderer` draws it once, with no window,
/// scroll view or UIKit view around it, and outside the app's environment (an agent tab's grid
/// card, `AgentCardRasterizer`). What a live view takes from those, a still is given here, and the
/// views that need it read it (`stillDrawing`):
///
/// - `containerWidth`: the width `containerRelativeFrame` sizes against live (the nearest scroll
///   view or window). Outside a window there is none: the person's chat bubble, 80% of it, drew
///   one letter wide down the card's edge (2026-12-04).
/// - UIKit draws a `Menu`, and `ImageRenderer` draws its placeholder for one (a yellow box with
///   a prohibited sign): `StillMenu` draws only its label in a still.
public struct StillDrawing: Equatable, Sendable {
    public var containerWidth: CGFloat

    public init(containerWidth: CGFloat) {
        self.containerWidth = containerWidth
    }
}

extension EnvironmentValues {
    /// Set while a view is drawn as a still (`View.stillDrawing(containerWidth:)`); nil live.
    @Entry public var stillDrawing: StillDrawing? = nil
}

extension View {
    /// Draws this view as a still (`StillDrawing`), in the app's tint (`CmuxMobileTheme.tint`):
    /// the app sets it at its root, and a picture drawn outside the app drew its buttons in the
    /// system's blue.
    public func stillDrawing(containerWidth: CGFloat) -> some View {
        environment(\.stillDrawing, StillDrawing(containerWidth: containerWidth))
            .tint(CmuxMobileTheme.standard.tint)
    }

    /// `containerRelativeFrame(.horizontal, alignment:)` at `length` of the container's width; in a
    /// still, the same frame against the still's container width.
    public func horizontalContainerRelativeFrame(alignment: Alignment = .center,
                                                 _ length: @escaping (CGFloat) -> CGFloat) -> some View {
        modifier(StillContainerRelativeFrame(alignment: alignment, length: length))
    }
}

struct StillContainerRelativeFrame: ViewModifier {
    let alignment: Alignment
    let length: (CGFloat) -> CGFloat
    @Environment(\.stillDrawing) private var still

    func body(content: Content) -> some View {
        if let still {
            content.frame(width: length(still.containerWidth), alignment: alignment)
        } else {
            content.containerRelativeFrame(.horizontal, alignment: alignment) { width, _ in length(width) }
        }
    }
}

/// A `Menu`, drawn in a still (`StillDrawing`) as a button with the same label: UIKit draws a
/// `Menu`, and `ImageRenderer` draws its placeholder for one. A picture has no taps, so the
/// button does nothing.
public struct StillMenu<Content: View, Label: View>: View {
    let content: Content
    let label: Label
    @Environment(\.stillDrawing) private var still

    public init(@ViewBuilder content: () -> Content, @ViewBuilder label: () -> Label) {
        self.content = content()
        self.label = label()
    }

    public var body: some View {
        if still != nil {
            Button {} label: { label }
        } else {
            Menu { content } label: { label }
        }
    }
}
#endif
