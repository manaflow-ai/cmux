import AppKit
import CmuxNextDesign
import CmuxNextIcons

extension TabHoverCardView {
    /// The tab's own glyph at `size`, tinted like the strip draws it (a favicon as is); nil for a tab with none.
    static func iconImage(_ icon: TabIcon?, tint: NSColor, size: CGFloat, scale: CGFloat) -> NSImage? {
        let cg: CGImage? = switch icon {
        case .image(let image)?: image.cgImage
        case .agentMark(let brand)?:
            TabAgentMarkCache.shared.image(brand: brand, tint: tint, size: size, scale: scale)
        case .terminalAgentMark(let brand)?:
            TabAgentMarkCache.shared.image(brand: brand, tint: tint, size: size, scale: scale, terminal: DesignSettings.shared.terminalAgentMarks)
        case .icon(let name)?:
            TabPackIconCache.shared.image(name: name, tint: tint, size: size, scale: scale)
                ?? TabSymbolCache.shared.image(named: IconCatalog.bundled.entry(for: name)?.sf ?? "questionmark.square.dashed",
                                               tint: tint, pointSize: size, size: size, scale: scale)
        case .symbol(let name)?:
            TabSymbolCache.shared.image(named: name, tint: tint, pointSize: Metrics.smallIconSize, size: size, scale: scale)
        case .none?, nil: nil
        }
        return cg.map { NSImage(cgImage: $0, size: NSSize(width: size, height: size)) }
    }
}
