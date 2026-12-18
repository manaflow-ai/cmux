import AppKit
import CmuxAgentBrands

extension SidebarItemRowView {
    /// New Agent Chat's agents (``SidebarItemInfo/agentTrio``) fanned (``AgentTrio``) on the icon column's leading
    /// edge, centered on the row, and its frame; nil when the item has none. The middle coin is 85% of the rows'
    /// optical glyph square, so the fan's height matches the other rows' glyphs. The image reads the appearance as
    /// it draws.
    func agentTrioGlyph(column: NSRect) -> (NSImage, NSRect)? {
        guard let agents = info.agentTrio, !agents.isEmpty else { return nil }
        let trio = AgentTrio(agents)
        let size = (SidebarStyle.rowGlyphOpticalSide * 0.85).rounded()
        let box = trio.boxSize(size: size)
        let key = AgentTrioGlyphKey(agents: trio.agents, size: size)
        let image: NSImage
        if let kept = agentTrioImage, kept.key == key {
            image = kept.image
        } else {
            guard let drawn = trio.nsImage(size: size) else { return nil }
            agentTrioImage = (key, drawn)
            image = drawn
        }
        let scale = window?.backingScaleFactor ?? 2
        let snap = { (value: CGFloat) in (value * scale).rounded() / scale }
        let x = SidebarStyle.iconColumnGlyphX(leading: column.minX, ink: CGRect(origin: .zero, size: box))
        return (image, NSRect(x: snap(x), y: snap(column.midY - box.height / 2), width: box.width, height: box.height))
    }
}

/// What a drawn fan shows: its agents and middle coin's size.
struct AgentTrioGlyphKey: Equatable {
    let agents: [String]
    let size: CGFloat
}
