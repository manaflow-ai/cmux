import AppKit
import CoreText
import CmuxNextDesign

/// Shortcut plates drawn directly (no subviews), as Yab's field draws them (yab-palette-spec.md, KeyGlyphs at 13.5):
/// one plate per key, each modifier its own (⌘K is ⌘ and K), on the quaternary fill with no edge, the legend in the
/// muted ink. A single glyph or letter sits on a square plate; a word ("esc", "F12") gets side padding. Return, tab
/// and delete print as the keyboard's glyphs (↩ ⇥ ⌫), escape as "esc" (``legend(_:)``). `keycaps` keeps the keys as
/// the shortcut has them (↩, ⇥: what search and the ranker read); a chord's second stroke (⌘J then S) draws after a
/// plain "then", never as a third plate of one shortcut.
final class PaletteKeycapsView: NSView {
    var keycaps: [String] = [] {
        didSet {
            guard keycaps != oldValue else { return }
            invalidateLayoutCache()
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    private struct LayoutCache {
        let font: NSFont
        let rowFont: NSFont
        let keycapSize: CGFloat
        let keycapPadding: CGFloat
        let keycapGap: CGFloat
        let keycapThen: String?
        let pieces: [Piece]
        let widths: [CGFloat]
        let metrics: [GlyphMetrics]
        let intrinsicSize: NSSize
    }

    struct GlyphMetricsKey: Hashable {
        let text: String
        let font: NSFont
    }

    struct GlyphMetrics: Equatable {
        let ink: CGRect
        let centersOwnInk: Bool
        let fallbackWidth: CGFloat
    }

    static let glyphMetricsCacheLimit = 64
    private(set) var glyphMetricsCache: [GlyphMetricsKey: GlyphMetrics] = [:]
    private var glyphMetricsOrder: [GlyphMetricsKey] = []
    private var glyphMetricsOrderHead = 0

    struct PlateKey: Equatable {
        let y: CGFloat
        let size: CGFloat
        let gap: CGFloat
        let radius: CGFloat
        let outlined: Bool
        let widths: [CGFloat]
        let pieces: [Piece]
    }

    private var layoutCache: LayoutCache?
    private(set) var cachedPlatePath: (key: PlateKey, path: NSBezierPath)?
    var measureGlyphInk: @MainActor (String, NSFont) -> CGRect = PaletteKeycapsView.defaultGlyphInk

    private func invalidateLayoutCache() {
        layoutCache = nil
        cachedPlatePath = nil
    }

    nonisolated override var isFlipped: Bool { true }

    /// Plates as a 1 pt outline with no fill: Raycast's foot keys, on the glass pill (Lucas 2026-12-08). Off in rows.
    var outlined = false {
        didSet { if outlined != oldValue { needsDisplay = true } }
    }
    /// The outline's ink alpha (Raycast's foot keys: 16 % over the pill).
    static let outlineAlpha: CGFloat = 0.16

    /// The line the legends center on, in this view's coordinates; nil is the view's middle. A foot button sets it
    /// to the foot's middle: the view's frame snaps to the window's pixel grid, which on a 1x screen moves the plate
    /// half a point off the label's line when the foot and the plate differ in parity.
    var legendMidY: CGFloat? {
        didSet {
            if legendMidY != oldValue { needsDisplay = true }
        }
    }

    /// The legend's font: KeyGlyphs' letters, 13.5 medium.
    static var font: NSFont { PaletteLayout.rowEmphasizedFont }

    /// The legend a plate prints for `key`: the keyboard's glyph for return, tab and delete (KeyGlyphs draws those
    /// as art), else what every other keycap in the app prints (`String.keycapLegend`: "esc", or the key itself).
    static func legend(_ key: String) -> String {
        switch key {
        case "↩", "⏎", "↵", "⌅", "\r": "↩"
        case "⇥", "\t": "⇥"
        case "⌫", "\u{8}", "\u{7F}": "⌫"
        case "⌦": "⌦"
        default: key.keycapLegend
        }
    }

    /// theme-scoped: read inside `performWithTheme` (draw) or for measuring.
    private var attributes: [NSAttributedString.Key: Any] {
        [.font: Self.font, .foregroundColor: Palette.textSecondary]
    }

    /// theme-scoped: read inside `performWithTheme` (draw) or for measuring.
    private var thenAttributes: [NSAttributedString.Key: Any] {
        [.font: PaletteLayout.rowFont, .foregroundColor: Palette.textTertiary]
    }

    /// What draws, left to right: each stroke's plates, a "then" between strokes.
    enum Piece: Equatable {
        case cap(String)
        case then
    }

    private var pieces: [Piece] {
        keycaps.keycapStrokes.enumerated().flatMap { index, stroke in
            (index == 0 ? [] : [Piece.then]) + stroke.map { Piece.cap(Self.legend($0)) }
        }
    }

    /// A plate's width for `cap`: square for one glyph or letter, else its legend and the side padding.
    func capWidth(_ cap: String) -> CGFloat {
        let legend = Self.legend(cap)
        let plate = PaletteLayout.keycapSize
        guard legend.count > 1 else { return plate }
        let text = (legend as NSString).size(withAttributes: attributes).width
        return max(plate, ceil(text) + PaletteLayout.keycapPadding * 2)
    }

    private func width(_ piece: Piece) -> CGFloat {
        switch piece {
        case .cap(let legend): capWidth(legend)
        case .then: ceil((PaletteStrings.keycapThen as NSString).size(withAttributes: thenAttributes).width) + PaletteLayout.keycapPadding * 2
        }
    }

    private func resolvedLayout() -> LayoutCache {
        let capFont = Self.font
        let rowFont = PaletteLayout.rowFont
        let keycapSize = PaletteLayout.keycapSize
        let keycapPadding = PaletteLayout.keycapPadding
        let keycapGap = PaletteLayout.keycapGap
        if let cached = layoutCache,
           cached.font == capFont,
           cached.rowFont == rowFont,
           cached.keycapSize == keycapSize,
           cached.keycapPadding == keycapPadding,
           cached.keycapGap == keycapGap,
           cached.keycapThen == nil || cached.keycapThen == PaletteStrings.keycapThen {
            return cached
        }
        let resolvedPieces = pieces
        let hasThen = resolvedPieces.contains(.then)
        let thenWord = hasThen ? PaletteStrings.keycapThen : nil
        let widths = resolvedPieces.map(width)
        let metrics = resolvedPieces.map { piece -> GlyphMetrics in
            switch piece {
            case .cap(let legend): return cachedGlyphMetrics(for: legend, font: capFont)
            case .then: return cachedGlyphMetrics(for: thenWord ?? PaletteStrings.keycapThen, font: rowFont)
            }
        }
        let intrinsic: NSSize
        if resolvedPieces.isEmpty {
            intrinsic = .zero
        } else {
            let total = widths.reduce(0, +) + keycapGap * CGFloat(resolvedPieces.count - 1)
            intrinsic = NSSize(width: total, height: keycapSize)
        }
        let built = LayoutCache(
            font: capFont,
            rowFont: rowFont,
            keycapSize: keycapSize,
            keycapPadding: keycapPadding,
            keycapGap: keycapGap,
            keycapThen: thenWord,
            pieces: resolvedPieces,
            widths: widths,
            metrics: metrics,
            intrinsicSize: intrinsic
        )
        layoutCache = built
        return built
    }

    override var intrinsicContentSize: NSSize {
        resolvedLayout().intrinsicSize
    }

    /// Where `text` draws in `rect` (flipped), on the pixel grid. Its ink is centered left to right. Up and down, a
    /// symbol key (⌘ ⌥ ⇧ ↩, arrows) or a word ("esc") centers its own ink; single letters, digits and punctuation
    /// center the font's capitals instead, so "," "'" "." and "_" keep their height on the line. The ink is the
    /// glyphs' outlines, unrounded (#48512).
    static func defaultGlyphInk(_ text: String, font: NSFont) -> CGRect {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        return CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    }

    static func defaultGlyphMetrics(_ text: String, font: NSFont, ink: CGRect? = nil) -> GlyphMetrics {
        let measuredInk = ink ?? defaultGlyphInk(text, font: font)
        let isSymbol = !text.isEmpty && text.unicodeScalars.allSatisfy {
            $0.properties.generalCategory == .otherSymbol || $0.properties.generalCategory == .mathSymbol
        }
        let isWord = text.count > 1 && text.allSatisfy(\.isLetter)
        let fallbackWidth = measuredInk.isEmpty ? (text as NSString).size(withAttributes: [.font: font]).width : 0
        return GlyphMetrics(ink: measuredInk, centersOwnInk: isSymbol || isWord, fallbackWidth: fallbackWidth)
    }

    func cachedGlyphMetrics(for text: String, font: NSFont) -> GlyphMetrics {
        let key = GlyphMetricsKey(text: text, font: font)
        if let cached = glyphMetricsCache[key] { return cached }
        let measured = Self.defaultGlyphMetrics(text, font: font, ink: measureGlyphInk(text, font))
        while glyphMetricsCache.count >= Self.glyphMetricsCacheLimit, glyphMetricsOrderHead < glyphMetricsOrder.count {
            glyphMetricsCache.removeValue(forKey: glyphMetricsOrder[glyphMetricsOrderHead])
            glyphMetricsOrderHead += 1
        }
        if glyphMetricsOrderHead >= Self.glyphMetricsCacheLimit {
            glyphMetricsOrder.removeFirst(glyphMetricsOrderHead)
            glyphMetricsOrderHead = 0
        }
        glyphMetricsCache[key] = measured
        glyphMetricsOrder.append(key)
        return measured
    }

    private func baseline(for metrics: GlyphMetrics, in rect: NSRect, capHeight: CGFloat) -> NSPoint {
        let y = metrics.centersOwnInk && !metrics.ink.isEmpty ? rect.midY + metrics.ink.midY : rect.midY + capHeight / 2
        let x = metrics.ink.isEmpty ? rect.midX - metrics.fallbackWidth / 2 : rect.midX - metrics.ink.midX
        return onDevicePixels(NSPoint(x: x, y: y))
    }

    /// `point` on the pixel grid of the context drawing now (the window's backing store, or a bitmap of
    /// another scale such as a 2x snapshot of a 1x window), else of the window.
    private func onDevicePixels(_ point: NSPoint) -> NSPoint {
        guard let context = NSGraphicsContext.current?.cgContext else {
            let scale = window?.backingScaleFactor ?? 2
            return NSPoint(x: (point.x * scale).rounded() / scale, y: (point.y * scale).rounded() / scale)
        }
        let toDevice = context.userSpaceToDeviceSpaceTransform
        let device = point.applying(toDevice)
        return CGPoint(x: device.x.rounded(), y: device.y.rounded()).applying(toDevice.inverted())
    }

    private func platePath(for layout: LayoutCache, y: CGFloat, radius: CGFloat) -> NSBezierPath {
        let key = PlateKey(y: y, size: layout.keycapSize, gap: layout.keycapGap, radius: radius,
                           outlined: outlined, widths: layout.widths, pieces: layout.pieces)
        if let cached = cachedPlatePath, cached.key == key { return cached.path }
        let path = NSBezierPath()
        var x: CGFloat = 0
        for index in layout.pieces.indices {
            let width = layout.widths[index]
            if case .cap = layout.pieces[index] {
                let rect = NSRect(x: x, y: y, width: width, height: layout.keycapSize)
                if outlined {
                    path.appendRoundedRect(rect.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5)
                } else {
                    path.appendRoundedRect(rect, xRadius: radius, yRadius: radius)
                }
            }
            x += width + layout.keycapGap
        }
        if outlined { path.lineWidth = 1 }
        cachedPlatePath = (key, path)
        return path
    }

    override func draw(_ dirtyRect: NSRect) {
        let layout = resolvedLayout()
        guard !layout.pieces.isEmpty else { return }
        let size = layout.keycapSize
        let gap = layout.keycapGap
        let y = (bounds.height - size) / 2
        let legendY = (legendMidY ?? bounds.midY) - size / 2
        let radius = PaletteLayout.keycapCornerRadius
        let plates = platePath(for: layout, y: y, radius: radius)
        performWithTheme {
            let capAttributes: [NSAttributedString.Key: Any] = [.font: layout.font, .foregroundColor: Palette.textSecondary]
            let thenAttrs: [NSAttributedString.Key: Any]? = layout.keycapThen == nil
                ? nil
                : [.font: layout.rowFont, .foregroundColor: Palette.textTertiary]
            if !plates.isEmpty {
                if outlined {
                    Palette.textPrimary.withAlphaComponent(Self.outlineAlpha).setStroke()
                    plates.stroke()
                } else {
                    // The quaternary fill of the muted ink (KeyGlyphs' `.quaternary`): the count badge's fill.
                    Palette.badgeFill.setFill()
                    plates.fill()
                }
            }
            var x: CGFloat = 0
            for index in layout.pieces.indices {
                let piece = layout.pieces[index]
                let width = layout.widths[index]
                let metrics = layout.metrics[index]
                let legendRect = NSRect(x: x, y: legendY, width: width, height: size)
                switch piece {
                case .cap(let legend):
                    (legend as NSString).draw(with: NSRect(origin: baseline(for: metrics, in: legendRect, capHeight: layout.font.capHeight), size: .zero),
                                              options: [], attributes: capAttributes)
                case .then:
                    let text = layout.keycapThen ?? PaletteStrings.keycapThen
                    let attrs = thenAttrs ?? [.font: layout.rowFont, .foregroundColor: Palette.textTertiary]
                    (text as NSString).draw(with: NSRect(origin: baseline(for: metrics, in: legendRect, capHeight: layout.rowFont.capHeight), size: .zero),
                                            options: [], attributes: attrs)
                }
                x += width + gap
            }
        }
    }
}
