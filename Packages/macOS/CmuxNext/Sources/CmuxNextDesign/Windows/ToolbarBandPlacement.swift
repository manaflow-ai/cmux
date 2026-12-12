public import AppKit
public import CmuxNextDesignTokens

/// Where the window's toolbar band (sidebar toggle, Back, Forward) sits in the top row: over the sidebar, on the
/// sidebar's side (R109). Over a left sidebar it starts one ink gap after the traffic lights; over a right one it is
/// the mirror image at the window's right edge, the toggle's ink as far in from that edge as the lights are from the
/// left one (``TopRowSpacing``), while the lights stay at the left. In full screen, with no lights, either side keeps
/// `space3` from its edge. The band grows from that edge with the sidebar's on-screen share (`presence`): 0 wide at
/// the edge, its gap closed, while the sidebar is hidden.
///
/// The window root's layout is the one caller and passes its `sidebarSide`, so the band, the sidebar header's reserve
/// and the reveal zone follow one value (the user, 2026-12-08: "these icons don't move to the right when I change the
/// sidebar to right side").
public struct ToolbarBandPlacement: Equatable, Sendable {
    /// The sidebar's side.
    public var side: SidebarSide
    /// The root's width.
    public var rowWidth: CGFloat
    /// The band at its full width (where a hover opens it to, also while it is closed).
    public var full: CGRect
    /// The band at `presence`.
    public var shown: CGRect

    /// - Parameters:
    ///   - side: The sidebar's side.
    ///   - rowWidth: The root's width.
    ///   - midY: The top row's line in the root.
    ///   - height: The band's height (``TopRowSpacing/buttonSide``).
    ///   - slots: The band's slots, laid out from its anchored edge.
    ///   - presence: How much of the band shows.
    ///   - lights: The traffic lights in the root, nil in full screen.
    ///   - gap: The ink gap between the lights and the toggle's glyph (``TopRowSpacing/glyphGap``).
    public init(side: SidebarSide, rowWidth: CGFloat, midY: CGFloat, height: CGFloat, slots: TopRowSpacing.Slots,
                presence: CGFloat, lights: CGRect?, gap: CGFloat) {
        (self.side, self.rowWidth) = (side, rowWidth)
        let width = slots.width, y = midY - height / 2
        switch side {
        case .left:
            let start = lights?.maxX ?? 0
            let lead = lights == nil ? Metrics.space3 : TopRowSpacing.leadingGap(gap: gap, leadingInk: slots.leadingInk)
            full = CGRect(x: start + lead, y: y, width: width, height: height)
            shown = CGRect(x: start + lead * presence, y: y, width: width * presence, height: height)
        case .right:
            // The lights' inset from the left edge, mirrored: the toggle's ink that far in from the right one.
            let trail = lights.map { max(Metrics.space1, $0.minX - slots.leadingInk) } ?? Metrics.space3
            full = CGRect(x: rowWidth - trail - width, y: y, width: width, height: height)
            shown = CGRect(x: rowWidth - trail * presence - width * presence, y: y, width: width * presence, height: height)
        }
    }

    /// The x span of the top row whose hover reveals the band's buttons (R83). Above the shown sidebar and its band;
    /// over a hidden sidebar the corner the band opens from up to the open band's toggle slot, the toggle plus its
    /// padding but not Back and Forward (the lights and the toggle on the left, the toggle at the right edge on the
    /// right); once revealed (`sticky`) the whole row, so the buttons stay until the pointer leaves the tab bar (Leo
    /// 2026-11-27: "they should stay until you move out of the top tab area / ... should only be around the sidebar
    /// toggle + maybe its constituent padding? including the back AND the forward button is a bit big..."). It reads
    /// the open band (`openBand`, pixel aligned), never its 0-wide collapsed frame (Lawrence 2026-10-09).
    /// - Parameters:
    ///   - openBand: ``full``, pixel aligned.
    ///   - slots: The band's slots (its toggle's is the one at the anchored edge).
    ///   - sidebar: The shown sidebar's frame in the root, nil while hidden.
    ///   - sticky: The buttons are revealed by the pointer or the band is open.
    /// - Returns: The span, inside `0...rowWidth`.
    public func revealSpan(openBand: CGRect, slots: TopRowSpacing.Slots, sidebar: CGRect?, sticky: Bool) -> ClosedRange<CGFloat> {
        let left = side == .left
        let toggle = (left ? slots.frames.first : slots.frames.last).map { openBand.minX + $0.x...openBand.minX + $0.x + $0.width }
            ?? openBand.minX...openBand.maxX
        let span: ClosedRange<CGFloat>
        if let sidebar {
            span = left ? 0...max(sidebar.maxX, openBand.maxX) : min(sidebar.minX, openBand.minX)...rowWidth
        } else if sticky {
            span = 0...rowWidth
        } else {
            span = left ? 0...toggle.upperBound : toggle.lowerBound...rowWidth
        }
        return min(rowWidth, max(0, span.lowerBound))...max(0, min(rowWidth, span.upperBound))
    }
}
