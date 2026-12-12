@_implementationOnly import CCmuxLayoutReducerFFI
public import CoreGraphics

/// Where the drag ghost draws for one motion frame, in screen space
/// (bottom-left origin): the tab image, the glass card that unfolds around
/// it, and the scale the whole ghost takes about `pivot`. The rules are Rust
/// (cmux-layout-reducer `tab_drag_ghost::GhostLayout`).
public nonisolated struct TabDragGhostLayout: Equatable, Sendable {
    /// The tab image before the scale.
    public var tab: CGRect
    /// The glass card before the scale: the tab itself at cardness 0, the
    /// full preview card (the tab at its top-left, content below) at 1.
    public var card: CGRect
    public var cardness: CGFloat
    public var scale: CGFloat
    /// The fixed point of the scale: the point the user grabbed, so a
    /// shrink over a drop target or the landing never slides the tab out
    /// from under the pointer (dogfood nxdog13).
    public var pivot: CGPoint

    /// `grabOffset` is the pointer's offset in the tab (y up) when the tab
    /// is `tabSize`; `cardSize` and `inset` are the full card's.
    public init(motion: TabDragGhostMotion, cardSize: CGSize, inset: CGFloat, grabOffset: CGPoint, tabSize: CGSize) {
        self.init(cmux_tab_drag_ghost_layout(motion.state, CmuxTabDragPoint(cardSize), inset,
                                             CmuxTabDragPoint(grabOffset), CmuxTabDragPoint(tabSize)))
    }

    private init(_ l: CmuxTabDragGhostLayout) {
        (tab, card, cardness, scale, pivot) = (l.tab.cg, l.card.cg, l.cardness, l.scale, l.pivot.cg)
    }

    private var raw: CmuxTabDragGhostLayout {
        CmuxTabDragGhostLayout(tab: CmuxTabDragRect(tab), card: CmuxTabDragRect(card), cardness: cardness, scale: scale,
                               pivot: CmuxTabDragPoint(pivot))
    }

    /// The grabbed point on a tab image drawn at `tab`: the same fraction
    /// of it as `grabOffset` is of `tabSize` (an inline slot can be wider).
    public static func grabPoint(in tab: CGRect, grabOffset: CGPoint, tabSize: CGSize) -> CGPoint {
        cmux_tab_drag_ghost_grab_point(CmuxTabDragRect(tab), CmuxTabDragPoint(grabOffset), CmuxTabDragPoint(tabSize)).cg
    }

    /// `point` after the scale.
    public func onScreen(_ point: CGPoint) -> CGPoint {
        cmux_tab_drag_ghost_on_screen_point(raw, CmuxTabDragPoint(point)).cg
    }

    /// `rect` after the scale.
    public func onScreen(_ rect: CGRect) -> CGRect {
        cmux_tab_drag_ghost_on_screen_rect(raw, CmuxTabDragRect(rect)).cg
    }
}
