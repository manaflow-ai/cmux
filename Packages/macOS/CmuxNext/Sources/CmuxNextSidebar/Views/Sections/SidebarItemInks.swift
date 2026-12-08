import AppKit
import CmuxAgentBrands
import CmuxNextDesign

/// The colors of a pinned item's glyph and of the well behind it, in the current theme (call inside
/// `performWithTheme`). Rules of the item's data and look alone: `SidebarItemRowView` paints them, the well in
/// `updateLayer()` (a layer) and the glyph where the row's state changes (an image view).
enum SidebarItemInks {
    /// The well behind the glyph, nil for none. A text-only item's swatch dot is the workspace color. A list row and a
    /// tile sit on the workspace color, or on their resting surface with no color and under a favicon, which draws in
    /// its own colors: a tile's is the raised surface on the tiles card (Safari's favorites), a list row's the quieter
    /// hover step.
    static func well(for info: SidebarItemInfo, style: SidebarItemRowView.Style, swatchDot: Bool) -> NSColor? {
        if swatchDot { return info.color.map(SidebarStyle.color) }
        guard style == .list || style == .favorite else { return nil }
        let rest = style == .favorite ? Palette.elevatedBackground : Palette.hoverFill
        return (info.favicon == nil ? info.color.map(SidebarStyle.color) : nil) ?? rest
    }

    /// The glyph's tint. An agent whose brand has no template mark keeps its own color. On a colored well the glyph
    /// takes the on-color ink. A tile, the active item and a `lit` one (a rail button, or an icon under the pointer or
    /// keyboard focus) are full strength; the rest is secondary.
    static func glyph(for info: SidebarItemInfo, style: SidebarItemRowView.Style, lit: Bool) -> NSColor {
        let agentTint = info.agentColor.flatMap { color -> NSColor? in
            guard let brand = info.brand else { return SidebarStyle.color(color) }
            return AgentBrandCatalog.templateImage(brand: brand, size: SidebarStyle.kindGlyphSize) == nil
                ? SidebarStyle.color(color) : nil
        }
        if let agentTint { return agentTint }
        if (style == .list || style == .favorite) && info.color != nil { return Palette.textOnPrimary }
        return style == .favorite || info.isActive || lit ? Palette.textPrimary : Palette.textSecondary
    }
}
