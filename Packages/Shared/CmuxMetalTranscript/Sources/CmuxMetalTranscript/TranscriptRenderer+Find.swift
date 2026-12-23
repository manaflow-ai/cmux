import CmuxMetalTranscriptCore
import CoreGraphics
import simd

/// Colours of one of Find's marks, by what they are fit from: the theme's, what the match stands on and its letters' own.
struct FindFit: Hashable {
    var base: SIMD4<Float>, surface: SIMD4<Float>, ink: SIMD4<Float>, current: Bool
}

/// The current match as it draws: its letters take a colour of their own.
struct FoundMatch {
    var block: Int, rects: [CGRect], ink: SIMD4<Float>

    func holds(_ glyph: PlacedGlyph) -> Bool {
        let x = CGFloat(glyph.x) + 0.5, y = CGFloat(glyph.y) - 1
        return rects.contains { x >= $0.minX && x < $0.maxX && y >= $0.minY && y < $0.maxY }
    }
}

/// Find's matches as the pane draws them (webviews `ui/findPaint.ts`, `ui/highlightContrast.ts`): each a fill behind its letters,
/// as tall as their font, the theme's colour fit to what it stands on (a bubble, a card, inline code, the page); the current
/// match stronger, its letters in a colour read on it.
extension TranscriptRenderer {
    /// How many matches of one block are marked: a line can be a whole file.
    private static let most = 2000

    func mark(_ visible: [TranscriptViewport.VisibleBlock], _ finder: TranscriptFinder, overlay: Overlay, scale: Float, snaps: Bool) -> FoundMatch? {
        guard let colors = finder.find?.colors else { return nil }
        let match = finder.match
        var found: FoundMatch?
        for block in visible {
            var ranges = finder.ranges(in: block.index).prefix(Self.most)
            let current = match.flatMap { $0.block == block.index ? $0.range : nil }
            if let current, !ranges.contains(current) { ranges.append(current) }
            guard !ranges.isEmpty else { continue }
            let slide = block.block.sideways?.shared?.isEmpty == true ? Slide()
                : scrolled(block, scale: scale, veiled: overlay.hoveredCard?.contains(block.index) == true)
            let kind = held(2, in: block, fades: true, shift: overlay.shift, scale: scale), top = Float(block.y) + overlay.shift
            let underlines = block.block.rects.filter { $0.color == MacColor.linkLine.index || $0.color == MacColor.link.index && $0.rect.height == 1 }
            for range in ranges {
                let rects = block.block.markRects(range), isCurrent = range == current
                guard let first = rects.first else { continue }
                let paint = fitted(isCurrent ? colors.current : colors.match, to: first, in: block.block, ink: isCurrent ? colors.ink : nil)
                if isCurrent { found = FoundMatch(block: block.index, rects: rects, ink: paint.ink) }
                func fill(_ rect: CGRect, _ color: SIMD4<Float>) {
                    let across = Self.pixels(Float(rect.minX) * scale - slide.by, Float(rect.maxX) * scale - slide.by, snaps: snaps)
                    let down = Self.pixels((top + Float(rect.minY)) * scale, (top + Float(rect.maxY)) * scale, snaps: snaps)
                    instances.append(QuadInstance(origin: SIMD2(across.at, down.at), size: SIMD2(across.length, down.length), uv: .zero,
                                                  color: color, radius: 0, corners: 0, kind: kind, clip: slide.clip))
                }
                for rect in rects {
                    fill(rect, paint.fill)
                    // A link's underline is over the fill, in its letters' own colour; it is the row right under it.
                    let ink = isCurrent ? SIMD4(paint.ink.x, paint.ink.y, paint.ink.z, 1) : palette[MacColor.link.index].vector
                    for line in underlines where line.rect.minY <= rect.maxY && line.rect.maxY > rect.minY && line.isDrawn(pointing: overlay.pointing(at: block.index)) {
                        let left = max(line.rect.minX, rect.minX), right = min(line.rect.maxX, rect.maxX)
                        if right > left { fill(CGRect(x: left, y: line.rect.minY, width: right - left, height: line.rect.height), ink) }
                    }
                }
            }
        }
        return found
    }

    /// `base` fit to what `rect` stands on in `laid`. `ink`: the current match's own; nil: the letters keep theirs.
    private func fitted(_ base: RGBA, to rect: CGRect, in laid: LaidBlock, ink: RGBA?) -> (fill: SIMD4<Float>, ink: SIMD4<Float>) {
        // In a box whose lines scroll in it together the card stays put: any of it is under any of them.
        let middle = laid.sideways?.shared == nil ? rect.midX : min(max(rect.midX, laid.sideways?.rect.minX ?? 0), laid.sideways?.rect.maxX ?? 0)
        var surface = palette.background
        for under in laid.rects where under.isDrawn(pointing: []) && under.rect.minY <= rect.minY + 1 && under.rect.maxY >= rect.maxY - 1
            && under.rect.minX <= middle && under.rect.maxX >= middle {
            surface = palette[under.color].over(surface)
        }
        let own = ink ?? laid.glyphs.first { glyph in
            CGFloat(glyph.x) >= rect.minX - 0.5 && CGFloat(glyph.x) < rect.maxX && CGFloat(glyph.y) >= rect.minY && CGFloat(glyph.y) <= rect.maxY
        }.map { glyph in
            // The page cannot read a link's colour, which is a mix in OKLab (`parseComputedColor`), and takes black or white for it.
            glyph.color == MacColor.link.index ? MacAgentPaneSelection.rgba(MacAgentPaneSelection.readable(on: surface.rgb)) : palette[glyph.color].over(surface)
        } ?? palette[.text]
        let key = FindFit(base: base.vector, surface: surface.vector, ink: own.vector, current: ink != nil)
        if let fit = fits[key] { return fit }
        let fit = MacAgentPaneSelection.fit(base: base.rgb, alpha: Double(base.a), surfaces: [surface.rgb], ink: own.rgb,
                                            floor: ink == nil ? MacAgentPaneSelection.found : MacAgentPaneSelection.current, freeInk: ink != nil)
        // As the page writes them: opaque but for a hair (`highlightCss`).
        let hair = { (color: MacAgentPaneSelection.RGB) in SIMD4(Float(color.r), Float(color.g), Float(color.b), 0.99) }
        if fits.count >= 256 { fits.removeAll() }
        fits[key] = (hair(fit.fill), hair(fit.ink))
        return (hair(fit.fill), hair(fit.ink))
    }
}

private extension RGBA {
    var vector: SIMD4<Float> { SIMD4(r, g, b, a) }
    var rgb: MacAgentPaneSelection.RGB { .init(r: Double(r), g: Double(g), b: Double(b)) }
    func over(_ under: RGBA) -> RGBA { RGBA(r * a + under.r * (1 - a), g * a + under.g * (1 - a), b * a + under.b * (1 - a)) }
}
