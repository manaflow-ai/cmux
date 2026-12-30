import AppKit
import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextIcons

/// The chat's and New Tab page's top right tools as the web header drew them (header/HeaderIcon.tsx, header.css), so
/// the native row keeps the icons, their size and their square. Leo 2026-12-09: "only 1 more thing needs to hapen in
/// that pr: the size of the icons neesd to be the same as they are in the current one. it's bigger and hte icons are
/// also differnt. is it possible to keep the current icons but just make it in swift?"
///
/// - A pack glyph (the web's `PACK_DRAWN_SYMBOLS`, globe and terminal, and pack names such as `view.list.short`): the
///   pack's paths in the web's 16 pt icon box at the web pack's stroke (icons/Icon.tsx `ICON_STROKE`), not snapped to
///   device pixels, as the page's SVG drew it.
/// - Any other SF Symbol: the image the page masked, the 32 pt regular symbol (or its pack override) the host drew for
///   it (`HarnessSymbolImages`), fitted into that box (`mask: center / contain`).
enum PaneToolbarHeaderGlyph {
    /// The web's `--grid-pill`: each tool's square, 24 pt at the default interface size.
    static var side: CGFloat { Metrics.scale(LayoutGrid.pill) }
    /// The web's `--grid-icon-box`: the glyph's box, 16 pt at the default interface size.
    static var box: CGFloat { Metrics.scale(LayoutGrid.iconBox) }
    /// The web pack's stroke at a 16 px icon (icons/iconSize.ts `ICON_STROKE` 1.25), in the pack's 24-unit grid.
    static let strokeUnits: CGFloat = 1.25 * 24 / 16
    /// The symbol size the page's template image is drawn at (`HarnessSymbolImages.pointSize`).
    static let symbolPointSize: CGFloat = 32
    /// Symbols the page drew from its own pack, never as SF Symbols (headerSymbols.ts `PACK_DRAWN_SYMBOLS`).
    static let packDrawn: Set<String> = ["globe", "terminal"]

    /// The glyph for tool symbol `name` in a `box`-point square, as a template image; nil leaves it to the button.
    static func image(_ name: String, box: CGFloat) -> NSImage? {
        if packDrawn.contains(name) {
            return pack(IconCatalog.bundled.name(overriding: name) ?? IconName(name), box: box)
        }
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil) else {
            return pack(IconCatalog.bundled.name(overriding: name) ?? IconName(name), box: box)
        }
        let config = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .regular)
        guard let drawn = NSImage.packOverride(forSymbol: name, pointSize: symbolPointSize)
            ?? symbol.withSymbolConfiguration(config) else { return nil }
        return fitted(drawn, box: box)
    }

    /// `source` scaled to fit a `box` square, centered (CSS `contain`).
    static func fitted(_ source: NSImage, box: CGFloat) -> NSImage? {
        let size = source.size
        guard size.width > 0, size.height > 0, box > 0 else { return nil }
        let scale = min(box / size.width, box / size.height)
        let drawn = NSSize(width: size.width * scale, height: size.height * scale)
        let image = NSImage(size: NSSize(width: box, height: box), flipped: false) { rect in
            source.draw(in: NSRect(x: (rect.width - drawn.width) / 2, y: (rect.height - drawn.height) / 2,
                                   width: drawn.width, height: drawn.height))
            return true
        }
        image.isTemplate = true
        return image
    }

    /// Pack icon `icon`'s line drawing in a `box` square at the web pack's stroke, unsnapped.
    static func pack(_ icon: IconName, box: CGFloat) -> NSImage? {
        guard box > 0, let drawing = IconPack.bundled.drawing(for: icon) else { return nil }
        let grid = IconPack.bundled.grid
        let layers: [(IconLayer, CGPath)] = drawing.layers(style: .line, accent: .none).compactMap { layer in
            var layer = layer
            if layer.op.strokes { layer.width = strokeUnits }
            return CGPath.icon(layer.d).map { (layer, $0) }
        }
        guard !layers.isEmpty else { return nil }
        let image = NSImage(size: NSSize(width: box, height: box), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            context.scaleBy(x: rect.width / grid, y: rect.height / grid)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            for (layer, path) in layers {
                context.saveGState()
                if layer.op.clears { context.setBlendMode(.destinationOut) } else { context.setAlpha(layer.alpha) }
                context.addPath(path)
                let ink = CGColor(gray: 0, alpha: 1) // colour-allow: a template image's mask; the button tints it
                if layer.op.strokes {
                    context.setStrokeColor(ink)
                    context.setLineWidth(layer.width)
                    context.setLineCap(layer.cap.cgLineCap)
                    context.setLineJoin(layer.join.cgLineJoin)
                    if !layer.dash.isEmpty { context.setLineDash(phase: layer.dashPhase, lengths: layer.dash) }
                    context.strokePath()
                } else {
                    context.setFillColor(ink)
                    context.fillPath(using: layer.rule.cgFillRule)
                }
                context.restoreGState()
            }
            context.endTransparencyLayer()
            context.restoreGState()
            return true
        }
        image.isTemplate = true
        return image
    }

    private struct CacheKey: Hashable {
        let name: String
        let box: CGFloat
    }

    @MainActor final class ButtonGlyphCache {
        private let maxEntries: Int
        private var entries: [CacheKey: NSImage] = [:]
        private var order: [CacheKey] = []
        private(set) var missCount = 0
        var count: Int { entries.count }

        init(maxEntries: Int = 16) {
            self.maxEntries = max(1, maxEntries)
        }

        func resolve(name: String, box: CGFloat, make: (String, CGFloat) -> NSImage?) -> NSImage? {
            let key = CacheKey(name: name, box: box)
            if let cached = entries[key] { return cached }
            missCount += 1
            guard let made = make(name, box) else { return nil }
            if order.count >= maxEntries {
                let evicted = order.removeFirst()
                entries.removeValue(forKey: evicted)
            }
            order.append(key)
            entries[key] = made
            return made
        }
    }

    /// Styles a page tool's button as the web header drew it (Leo 2026-12-09: "is it possible to keep the current icons
    /// but just make it in swift?"); `fallback` draws a name neither path knows.
    @MainActor static func style(_ button: TitlebarBandButton, fallback: @escaping (String, CGFloat) -> NSImage?) {
        let cache = ButtonGlyphCache()
        button.controlSide = { side }
        button.symbolPointSize = { box }
        button.customImage = { name, box in
            cache.resolve(name: name, box: box) { image($0, box: $1) ?? fallback($0, $1) }
        }
    }

    /// How far right the row starts so a trailing page tool, smaller than the tab row's square, keeps its center on
    /// the pane's trailing control column, as the square it replaces did.
    @MainActor static func nudge(_ buttons: [TitlebarBandButton], folded: Set<Int>, zoomed: Bool, side row: CGFloat) -> CGFloat {
        guard !zoomed, let last = buttons.indices.last(where: { !folded.contains($0) }),
              let own = buttons[last].controlSide?() else { return 0 }
        return max(0, (row - own) / 2)
    }

    /// A button's frame in a row `row` tall: a page tool's square centered on the row's line, else the row's square.
    @MainActor static func frame(_ button: TitlebarBandButton, x: CGFloat, y: CGFloat, width: CGFloat, row: CGFloat) -> NSRect {
        let height = button.controlSide?() ?? row
        return NSRect(x: x, y: y + ((row - height) / 2).rounded(), width: width, height: height)
    }
}
