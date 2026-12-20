#if os(iOS)
import CmuxSpinner
import SwiftUI

/// A view drawn as a picture rather than live (an agent tab's grid card, `AgentCardRasterizer`),
/// once, without the scroll view and UIKit views the live card has around it. `ImageRenderer` drew
/// it with no window at all and outside the app's environment; `TabsKitStill` now hosts it in a
/// window of its own, and the rows below still draw here exactly as the live card shows them. What
/// a live view takes from those, a still is given here, and the views that need it read it
/// (`stillDrawing`):
///
/// - `containerWidth`: the width `containerRelativeFrame` sizes against live (the nearest scroll
///   view or window). Outside a window there is none: the person's chat bubble, 80% of it, drew
///   one letter wide down the card's edge (2026-12-04).
/// - UIKit draws a `Menu`, and `ImageRenderer` draws its placeholder for one (a yellow box with
///   a prohibited sign): `StillMenu` draws only its label in a still.
/// - `ImageRenderer` draws a scroll view's content as nothing (a code card's body and a table drew
///   blank): `HorizontalScroll` draws its content at the scroll's start in a still.
/// - A spinner is a UIKit view: in a still it draws its rest frame in SwiftUI
///   (`cmuxSpinnerDrawsStill`; a running turn's Working row drew the placeholder).
public struct StillDrawing: Equatable, Sendable {
    public var containerWidth: CGFloat

    public init(containerWidth: CGFloat) {
        self.containerWidth = containerWidth
    }
}

extension EnvironmentValues {
    /// Set while a view is drawn as a still (`View.stillDrawing(containerWidth:)`); nil live.
    @Entry public var stillDrawing: StillDrawing? = nil
    /// In a still, the trailing fade a `HorizontalScroll` draws when its content runs past its
    /// edge (`TrailingOverflowFade`'s width).
    @Entry var stillOverflowFade: CGFloat? = nil
    /// Set on a live view drawn inside a grid card (`AgentTabCard`): its `StillMenu`s draw only their
    /// labels, as in a still. A card is one element ("<title>, tab"), but a `Menu` is a UIKit control
    /// and stays an accessibility element through SwiftUI's `accessibilityRepresentation`: the open
    /// chat's card left a row's "More" in the tree, at card scale over the grid's bar (2026-12-19).
    @Entry public var menusDrawLabels = false
}

extension View {
    /// Draws this view as a still (`StillDrawing`), its spinners at rest, in the app's tint
    /// (`CmuxMobileTheme.tint`): the app sets it at its root, and a picture drawn outside the app
    /// drew its buttons in the system's blue.
    public func stillDrawing(containerWidth: CGFloat) -> some View {
        environment(\.stillDrawing, StillDrawing(containerWidth: containerWidth))
            .environment(\.cmuxSpinnerDrawsStill, true)
            .tint(CmuxMobileTheme.standard.tint)
    }

    /// `containerRelativeFrame(.horizontal, alignment:)` at `length` of the container's width; in a
    /// still, the same frame against the still's container width.
    public func horizontalContainerRelativeFrame(alignment: Alignment = .center,
                                                 _ length: @escaping (CGFloat) -> CGFloat) -> some View {
        modifier(StillContainerRelativeFrame(alignment: alignment, length: length))
    }
}

extension View {
    /// The content of a `HorizontalScroll` as wide as the scroll view when `fills` (its lines
    /// wrap): `containerRelativeFrame(.horizontal, alignment:)`, the scroll view being the
    /// container. A still's `HorizontalScroll` offers its content its width itself.
    public func scrollContentFrame(fills: Bool, alignment: Alignment) -> some View {
        modifier(StillScrollContentFrame(fills: fills, alignment: alignment))
    }
}

struct StillScrollContentFrame: ViewModifier {
    let fills: Bool
    let alignment: Alignment
    @Environment(\.stillDrawing) private var still

    func body(content: Content) -> some View {
        if still != nil {
            content
        } else {
            content.containerRelativeFrame(fills ? .horizontal : [], alignment: alignment)
        }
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

/// `ScrollView(.horizontal)` (code, diffs, tables); in a still (`StillDrawing`), its content at
/// the scroll's start, clipped to its width, with the trailing fade the live view draws when the
/// content runs past its edge (`TrailingOverflowFade`): `ImageRenderer` draws a scroll view's
/// content as nothing. `fillsWidth`: the content is as wide as the scroll view (its lines wrap,
/// `scrollContentFrame(fills:alignment:)`), else as wide as it wants.
public struct HorizontalScroll<Content: View>: View {
    let fillsWidth: Bool
    let content: Content
    @Environment(\.stillDrawing) private var still
    @Environment(\.stillOverflowFade) private var fade

    public init(fillsWidth: Bool = false, @ViewBuilder content: () -> Content) {
        self.fillsWidth = fillsWidth
        self.content = content()
    }

    public var body: some View {
        if still != nil {
            StillHorizontalScroll(fillsWidth: fillsWidth, fade: fade ?? 0) { content }
                .clipped()
                // The live fade is a mask from opaque to clear (`TrailingOverflowFade`); this is the
                // same mask, laid out by the same layout so it fades only content that runs past the
                // edge. It erased with `.blendMode(.destinationOut)` before: in a card's picture
                // (`ImageRenderer`) that cut through the card's own background to the picture's
                // ground, a white strip down a light diff card's right edge
                // (AgentCardPictureMatchesLiveTests running-light: 21,720 px).
                .mask {
                    StillHorizontalScroll(fillsWidth: fillsWidth, fade: fade ?? 0) {
                        content.hidden()
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        Rectangle()
                    }
                }
        } else {
            ScrollView(.horizontal) { content }
        }
    }
}

/// A still's horizontal scroll view at its start: the content at the leading edge, offered the
/// width when it fills it and its ideal width otherwise (as a scroll view offers it), and the
/// fade (the second subview) on the trailing edge when the content runs past it, as the live
/// view decides (`TrailingOverflowFade`: content more than 1 pt wider than the scroll view), and
/// a third subview over the rest of the width (the opaque part of the fade's mask).
struct StillHorizontalScroll: Layout {
    let fillsWidth: Bool
    let fade: CGFloat

    private func offer(_ width: CGFloat?, _ height: CGFloat?) -> ProposedViewSize {
        ProposedViewSize(width: fillsWidth ? width : nil, height: height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let size = content.sizeThatFits(offer(proposal.width, proposal.height))
        return CGSize(width: proposal.width ?? size.width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let content = subviews.first else { return }
        let offered = offer(bounds.width, proposal.height)
        content.place(at: bounds.origin, anchor: .topLeading, proposal: offered)
        guard subviews.count > 1 else { return }
        let overflows = content.sizeThatFits(offered).width > bounds.width + 1
        let width = overflows ? min(fade, bounds.width) : 0
        subviews[1].place(at: CGPoint(x: bounds.maxX - width, y: bounds.minY), anchor: .topLeading,
                          proposal: ProposedViewSize(width: width, height: bounds.height))
        guard subviews.count > 2 else { return }
        subviews[2].place(at: bounds.origin, anchor: .topLeading,
                          proposal: ProposedViewSize(width: bounds.width - width, height: bounds.height))
    }
}

/// A `Menu`, drawn in a still (`StillDrawing`) as a button with the same label: UIKit draws a
/// `Menu`, and `ImageRenderer` draws its placeholder for one. A picture has no taps, so the
/// button does nothing.
public struct StillMenu<Content: View, Label: View>: View {
    let content: Content
    let label: Label
    @Environment(\.stillDrawing) private var still
    @Environment(\.menusDrawLabels) private var labelsOnly

    public init(@ViewBuilder content: () -> Content, @ViewBuilder label: () -> Label) {
        self.content = content()
        self.label = label()
    }

    public var body: some View {
        if still != nil || labelsOnly {
            Button {} label: { label }
        } else {
            Menu { content } label: { label }
        }
    }
}
#endif
