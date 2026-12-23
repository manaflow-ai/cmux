import CmuxMetalTranscriptCore
import CoreGraphics
import Foundation
import simd

/// The comments on a transcript's words: a wash behind the words, under their letters, and what stands on them, over everything.
extension TranscriptRenderer {
    func draw(_ notes: NoteBoard, _ visible: [TranscriptViewport.VisibleBlock], overlay: Overlay, scale: Float, snaps: Bool) {
        for words in notes.washed { wash(words, visible, overlay: overlay, scale: scale, snaps: snaps) }
        for one in notes.shown { put(one.card, at: one.frame.origin, shift: overlay.shift, scale: scale) }
    }

    /// The page's `::highlight`: behind each line of words, as tall as their font.
    private func wash(_ words: TranscriptSelection, _ visible: [TranscriptViewport.VisibleBlock], overlay: Overlay, scale: Float, snaps: Bool) {
        for block in visible where block.index >= words.lower.block && block.index <= words.upper.block {
            guard let (from, to) = words.range(in: block.index, length: (block.block.text as NSString).length), from < to else { continue }
            let slide = scrolled(block, scale: scale, veiled: false), top = Float(block.y) + overlay.shift
            let kind = held(2, in: block, fades: true, shift: overlay.shift, scale: scale)
            for rect in block.block.markRects(from..<to) {
                let across = Self.pixels(Float(rect.minX) * scale - slide.by, Float(rect.maxX) * scale - slide.by, snaps: snaps)
                let down = Self.pixels((top + Float(rect.minY)) * scale, (top + Float(rect.maxY)) * scale, snaps: snaps)
                instances.append(QuadInstance(origin: SIMD2(across.at, down.at), size: SIMD2(across.length, down.length), uv: .zero,
                                              color: color(MacColor.noteWash.index), radius: 0, corners: 0, kind: kind, clip: slide.clip))
            }
        }
    }

    /// A card with every edge of its boxes on whole pixels, as a browser paints one. A mark's layer starts on a whole pixel, and an odd
    /// number of them across puts its middle, which it is placed by, on one: it is half a pixel in.
    func put(_ card: NoteCard, at origin: CGPoint, shift: Float, scale: Float) {
        var from = SIMD2(Float(origin.x) * scale, (Float(origin.y) + shift) * scale)
        if card.isLayer {
            let half = (Float(card.size.width) * scale).truncatingRemainder(dividingBy: 2) / 2
            from = SIMD2(from.x.rounded(.down) + half, from.y.rounded(.down) + half)
        }
        func pixels(_ rect: CGRect) -> (at: SIMD2<Float>, size: SIMD2<Float>) {
            let low = from + SIMD2(Float(rect.minX), Float(rect.minY)) * scale, high = from + SIMD2(Float(rect.maxX), Float(rect.maxY)) * scale
            guard !card.isLayer else { return (low, high - low) }
            let at = SIMD2(Self.whole(low.x), Self.whole(low.y))
            return (at, SIMD2(Self.whole(high.x), Self.whole(high.y)) - at)
        }
        let whole = pixels(CGRect(origin: .zero, size: card.size))
        for shadow in card.shadows {
            // CSS blurs by half of what it is told.
            let sigma = Float(shadow.blur) / 2 * scale, spread = Float(shadow.spread) * scale
            let origin = whole.at + SIMD2(-3 * sigma - spread, Float(shadow.down) * scale - 3 * sigma - spread)
            above.append(QuadInstance(origin: origin, size: whole.size + 2 * spread + 6 * sigma, uv: .zero,
                                      color: color(shadow.color), radius: Float(shadow.radius) * scale, corners: 15, kind: 5, stroke: sigma))
        }
        for rect in card.rects {
            let box = pixels(rect.rect)
            above.append(QuadInstance(origin: box.at, size: box.size, uv: SIMD4(rect.foot * scale, 0, 0, 0), color: color(rect.color),
                                      radius: rect.radius * scale, corners: UInt32(rect.corners), kind: 2,
                                      stroke: rect.strokeWidth > 0 ? max(1, rect.strokeWidth * scale) : 0, strokeColor: color(rect.strokeColor)))
        }
        for glyph in card.glyphs {
            let pen = from.x + glyph.x * scale, at = pen.rounded(.down)
            let step = min(GlyphAtlas.subpixelSteps - 1, Int(((pen - at) * Float(GlyphAtlas.subpixelSteps)).rounded(.down)))
            guard let entry = atlas.entry(font: glyph.font, glyph: glyph.glyph, subpixel: step) else { continue }
            above.append(QuadInstance(origin: SIMD2(at + Float(entry.left), Self.whole(from.y + glyph.y * scale) - Float(entry.top)),
                                      size: SIMD2(Float(entry.width), Float(entry.height)),
                                      uv: SIMD4(Float(entry.x), Float(entry.y), Float(entry.width), Float(entry.height)),
                                      color: entry.color ? SIMD4(1, 1, 1, 1) : color(glyph.color), radius: 0, corners: 0, kind: entry.color ? 1 : 0))
        }
    }
}
