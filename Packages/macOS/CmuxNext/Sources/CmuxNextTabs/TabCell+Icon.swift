import AppKit
import CmuxNextDesign
import CmuxNextIcons

extension TabCell {
    /// The tab icon tinted `tint`, at the cell's icon size and scale.
    func iconImage(tint: NSColor) -> CGImage? {
        switch item.icon {
        case .none:
            // A pinned tab is icon-only: without an icon of its own it shows a pin.
            // An unpinned tab with no icon draws none: its glass tint (`TabCell+Glass`) says its color.
            guard item.isPinned else { return nil }
            return TabPackIconCache.shared.image(name: .statePinned, tint: tint, size: metrics.iconSize, scale: scale)
                ?? TabSymbolCache.shared.image(named: "pin.fill", tint: tint, pointSize: Metrics.smallIconSize, size: metrics.iconSize, scale: scale)
        case .image(let image): return image.cgImage
        case .agentMark(let brand):
            return TabAgentMarkCache.shared.image(brand: brand, tint: tint, size: metrics.iconSize, scale: scale)
                ?? TabPackIconCache.shared.image(name: .tabTerminal, tint: tint, size: metrics.iconSize, scale: scale)
        case .terminalAgentMark(let brand):
            return TabAgentMarkCache.shared.image(brand: brand, tint: tint, size: metrics.iconSize, scale: scale, terminal: metrics.terminalAgentMarks)
                ?? TabPackIconCache.shared.image(name: .tabTerminal, tint: tint, size: metrics.iconSize, scale: scale)
        case .icon(let name):
            // The pack fills the icon box; without a drawing, the catalog's SF Symbol at text size.
            return TabPackIconCache.shared.image(name: name, tint: tint, size: metrics.iconSize, scale: scale)
                ?? TabSymbolCache.shared.image(named: IconCatalog.bundled.entry(for: name)?.sf ?? "questionmark.square.dashed",
                                               tint: tint, pointSize: metrics.iconSize, size: metrics.iconSize, scale: scale)
        case .symbol(let name):
            return TabSymbolCache.shared.image(
                named: name,
                tint: tint,
                pointSize: Metrics.smallIconSize,
                size: metrics.iconSize,
                scale: scale
            )
        }
    }
}
