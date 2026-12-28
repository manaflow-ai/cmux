import AppKit
import CmuxAgentBrands
import CmuxNextDesign
import CmuxNextIcons

/// Per-row cache for custom harness SF Symbol images and single-pass agent mark + fallback tint
/// resolution so repeated `WorkspaceRowView.configure` passes skip CoreUI symbol lookups when
/// `(name, side)` is unchanged and avoid evaluating `registeredAgentMark` twice per configure.
@MainActor
struct AgentIconSymbolCache {
    private var cached: (name: String, side: CGFloat, image: NSImage)?
    var resolve: @MainActor (String, CGFloat) -> NSImage? = AgentIconSymbolCache.defaultResolve

    static func defaultResolve(_ name: String, side: CGFloat) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: side * 0.82, weight: .regular)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        image?.isTemplate = true
        return image
    }

    mutating func image(named name: String, side: CGFloat) -> NSImage? {
        if let cached, cached.name == name, cached.side == side { return cached.image }
        guard let image = resolve(name, side) else { return nil }
        cached = (name, side, image)
        return image
    }

    mutating func iconImage(_ icon: SidebarAgentIcon, side: CGFloat) -> NSImage? {
        switch icon {
        case .image(let favicon):
            let image = NSImage(cgImage: favicon.image, size: NSSize(width: side, height: side))
            image.isTemplate = false
            return image
        case .symbol(let name):
            return image(named: name, side: side)
        }
    }

    mutating func resolveAgentMark(_ workspace: SidebarWorkspace, variant: SidebarAgentMarkVariant,
                                   placeholder: Bool) -> (image: NSImage?, fallbackColor: GroupColor?) {
        guard !placeholder else { return (nil, nil) }
        let side = variant == .replacesStatus ? SidebarStyle.statusGlyphSize : SidebarStyle.indicatorSize
        let registered = workspace.agentIcon.flatMap { iconImage($0, side: side) }
            ?? workspace.agentBrand.flatMap { AgentBrandCatalog.templateImage(brand: $0, size: side) }
        let fallbackColor: GroupColor? = (workspace.kind == .harness && registered == nil)
            ? SidebarItemInfo.stableAgentColor(for: workspace.id.rawValue)
            : nil
        guard variant != .off else { return (nil, fallbackColor) }
        let image = registered
            // A harness workspace with no registered mark draws its kind's symbol, in its stable colour.
            ?? (workspace.kind == .harness ? NSImage.icon(symbol: workspace.kind.symbol, size: side) : nil)
        return (image, fallbackColor)
    }
}
