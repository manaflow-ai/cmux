public import CmuxNextDesign
public import CoreGraphics

/// How a colored workspace says its color (`workspaceColors.indicatorStyle`), on every row that draws a workspace: the
/// list's row (`WorkspaceRowView`, from ``SidebarLayoutOptions/rowContent``) and a pinned workspace's band item
/// (`SidebarItemRowView`, from ``SidebarModel/resolvedItemInfo``). One rule for both, so pinning a workspace never changes
/// how its color draws (Lawrence 2026-12-06: "workspaces/tab color needs to apply to pinned workspaces/screens/tabs
/// properly"; #75022 gave the list row the glass and left a pinned row on the old dot, or no color at all).
///
/// ```swift
/// let look = WorkspaceColorLook(color: ws.color ?? ws.icon?.color, showsColors: true, style: .glass)
/// let alpha = look?.glassAlpha(.init(selected: true)) // the glass at its selected step
/// ```
public nonisolated struct WorkspaceColorLook: Hashable, Sendable {
    /// The workspace's color.
    public var color: GroupColor
    /// How it draws: `glass`, `leftRail` or `fill` (`dot` draws no look: the swatch icon says the color).
    public var style: WorkspaceColorIndicatorStyle

    /// `color` drawn in `style`.
    public init(_ color: GroupColor, style: WorkspaceColorIndicatorStyle) {
        (self.color, self.style) = (color, style)
    }

    /// The look of a workspace whose color is `color` (its own, else its icon's), or nil when colors are off, the style
    /// is `dot` or there is no color.
    public init?(color: GroupColor?, showsColors: Bool, style: WorkspaceColorIndicatorStyle) {
        guard showsColors, style != .dot, let color else { return nil }
        self.init(color, style: style)
    }

    /// The icon a workspace row shows beside `look`: the glass, rail or fill says the color, so a bare swatch would say
    /// it twice (dropped); a symbol or emoji stays. With colors off every icon draws uncolored.
    public static func icon(_ icon: WorkspaceIcon?, look: WorkspaceColorLook?, showsColors: Bool) -> WorkspaceIcon? {
        guard showsColors else { return icon?.uncolored }
        if look != nil, case .swatch? = icon { return nil }
        return icon
    }

    /// A row's state, as the look steps with it.
    public struct State: Hashable, Sendable {
        /// The shown workspace (or the drop target).
        public var selected = false
        /// In the multi-selection, or shown in another window.
        public var softSelected = false
        public var hovered = false
        /// An archived row's dimming (1: none).
        public var dim: CGFloat = 1

        public init(selected: Bool = false, softSelected: Bool = false, hovered: Bool = false, dim: CGFloat = 1) {
            (self.selected, self.softSelected, self.hovered, self.dim) = (selected, softSelected, hovered, dim)
        }
    }

    /// The glass wash's opacity in `state` (``GroupColor/glassAlpha`` stepped by ``GroupColor/glassStep``), the one
    /// strength a list row and a pinned item draw.
    public func glassAlpha(_ state: State) -> CGFloat {
        GroupColor.glassAlpha * GroupColor.glassStep(selected: state.selected, softSelected: state.softSelected, hovered: state.hovered) * state.dim
    }

    /// The `fill` style's opacity of the swatch at rest, hovered, softly selected and selected.
    public static let fillAlpha: (rest: CGFloat, hover: CGFloat, soft: CGFloat, selected: CGFloat) = (0.26, 0.34, 0.40, 0.52)

    /// The swatch's opacity over the row in `state`: the `fill` style's steps, or a washed `leftRail` row's wash (stepped
    /// up on hover, doubled when selected); 0 for a row that paints no fill (the glass, an unwashed rail).
    public func fillAlpha(_ state: State, rail: WorkspaceRailLook = .standard) -> CGFloat {
        switch style {
        case .fill:
            let a = Self.fillAlpha
            return (state.selected ? a.selected : state.softSelected ? a.soft : state.hovered ? a.hover : a.rest) * state.dim
        case .leftRail where rail.wash > 0:
            let w = rail.wash
            return (state.selected ? w * 2 : state.softSelected ? w * 1.5 : state.hovered ? w * 1.3 : w) * state.dim
        default:
            return 0
        }
    }
}
