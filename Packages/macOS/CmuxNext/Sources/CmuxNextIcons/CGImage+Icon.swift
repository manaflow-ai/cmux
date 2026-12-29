public import CoreGraphics

public nonisolated extension CGImage {
    /// A bitmap of `name` from the pack at `size` points (at least
    /// `CGFloat.iconFloor`) and `scale` pixels per point, inked in `tint`,
    /// for layer-backed views that draw bitmaps. Nil when the pack has no
    /// drawing for `name`; the caller draws the catalog's SF Symbol instead.
    static func icon(_ name: IconName, size: CGFloat, scale: CGFloat, tint: CGColor, style: IconStyle = .line) -> CGImage? {
        let side = max(CGFloat.iconFloor, size)
        guard let drawing = IconPack.bundled.drawing(for: name) else { return nil }
        let drawn = IconCatalog.bundled.style(style, for: name, size: side)
        let pixels = Int((side * scale).rounded())
        guard pixels > 0, let space = IconRasters.srgbSpace else { return nil }
        if tint.alpha >= 1 {
            let glyph = IconRasters.Glyph(name: name.rawValue, style: style, symbol: nil)
            if let mask = IconRasters.shared.bitmap(glyph, side: side, scale: scale, resolve: {
                .drawing(drawing.layers(style: drawn, accent: .none))
            }) {
                if tint == CGColor.black { return mask }
                guard let context = CGContext(
                    data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { return nil }
                let rect = CGRect(x: 0, y: 0, width: pixels, height: pixels)
                context.clip(to: rect, mask: mask)
                context.setFillColor(tint)
                context.fill(rect)
                return context.makeImage()
            }
        }
        let layers = drawing.layers(style: drawn, accent: .none)
        guard let context = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        // `drawIcon` draws y-down.
        context.translateBy(x: 0, y: CGFloat(pixels))
        context.scaleBy(x: 1, y: -1)
        context.drawIcon(layers, in: CGRect(x: 0, y: 0, width: pixels, height: pixels), grid: IconPack.bundled.grid, ink: tint)
        return context.makeImage()
    }
}
