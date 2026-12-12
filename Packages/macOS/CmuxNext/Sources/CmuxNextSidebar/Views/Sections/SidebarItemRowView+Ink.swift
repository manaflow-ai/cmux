import AppKit
import CmuxNextDesign

/// Where an item's glyph ink draws, and what tests read of the drawn glyph and title.
extension SidebarItemRowView {
    /// A `side` square whose drawn ink, not its square, sits in the icon column `column` and on the column's center line,
    /// on the device pixel grid: the ink centers in the rows' one optical glyph square (`SidebarOpticalGlyph`, #42431), so
    /// a wide glyph starts on the column's leading edge and a narrow one centers under it. Without measurable ink, the square itself takes the rule.
    /// A favicon is a picture (`rowFaviconOptics`), centered on that square (Lawrence 2026-12-04), and so is an emoji: fitted
    /// as a line glyph, a wide emoji ran up to 1.25 times past the square, its center 1.25 pt right of a dot's beside it.
    func inkColumnGlyphFrame(side: CGFloat, column: NSRect) -> NSRect {
        let scale = window?.backingScaleFactor ?? 2
        var optics = info.favicon != nil ? SidebarStyle.rowFaviconOptics : SidebarStyle.rowGlyphOptics
        if info.favicon == nil, info.emoji != nil { optics.fit = .picture }
        if let image = icon.image, let ink = SidebarGlyphInk.shared.box(of: image, glyph: glyphKey),
           let frame = optics.frame(imageSize: image.size, ink: ink, leading: column.minX + (SidebarStyle.rowGlyphOptics.target - optics.target) / 2,
                                    centerY: column.midY, flipped: isFlipped, scale: scale) {
            return frame
        }
        let snap = { (value: CGFloat) in (value * scale).rounded() / scale }
        let ink = icon.image.flatMap { SidebarGlyphInk.shared.box(of: $0, glyph: glyphKey) } ?? CGRect(x: 0, y: 0, width: side, height: side)
        let x = SidebarStyle.bandGlyphX(leading: column.minX, ink: ink)
        return NSRect(x: snap(x), y: snap(column.midY - ink.midY),
                      width: side, height: side)
    }

    /// `ink` (top-left origin, in `image`'s points) as an image view of `frame` draws it, scaled to the frame.
    static func drawnInk(_ ink: CGRect, image: NSImage, in frame: CGRect) -> CGRect {
        let k = image.size.width > 0 ? frame.width / image.size.width : 1
        return CGRect(x: frame.minX + ink.minX * k, y: frame.minY + ink.minY * k, width: ink.width * k, height: ink.height * k)
    }

    /// The glyph drawn now (tests).
    var glyphImage: NSImage? { icon.image }
    /// Where the caption's text draws (tests): its alignment rect, without the label cell's 2 pt side
    /// padding, so it compares with a workspace title (a marquee label, which draws at its frame's edge).
    var titleFrame: CGRect {
        guard !title.isHidden else { return .zero }
        return title.frame.width > 0 ? title.alignmentRect(forFrame: title.frame) : title.frame
    }
    /// Where the title's leading fade may start (`SidebarMarqueeTitle`): after the row's last leading glyph (the pin, the
    /// icon, the color dot or well), else on the row's lead column, as a workspace title's fade starts.
    var titleFadeStart: CGFloat {
        let ends: [CGFloat?] = [pin.isHidden ? nil : pin.frame.maxX, icon.image == nil || icon.isHidden ? nil : icon.frame.maxX,
                                chip.frame.width > 0 ? chip.frame.maxX : nil, avatarView.isHidden ? nil : avatarView.frame.maxX]
        return ends.compactMap(\.self).max() ?? bandColumns(in: bounds).lead
    }
    /// The sidebar list this item draws in (a Pinned band), if any.
    var enclosingSidebarList: SidebarListView? {
        var node = superview
        while let view = node, !(view is SidebarListView) { node = view.superview }
        return node as? SidebarListView
    }
    /// The drawn title or caption (tests).
    var titleText: String { title.stringValue }
}
