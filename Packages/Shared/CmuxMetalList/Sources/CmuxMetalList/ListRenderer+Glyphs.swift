import CmuxMetalListCore
import CoreGraphics
import simd

/// What places a glyph run's glyphs: the display and item it is, and every input its pens' pixels and quarter-pixel
/// phases depend on. A run whose pens are absolute pixels (no `rasterOrigin`) depends on the row's x and the item's
/// motion bit for bit; one drawn from a raster origin does not (its glyphs sit at offsets from that origin's pixel).
struct ListGlyphRunKey: Hashable {
    var display: ObjectIdentifier
    var item: Int
    var originX: UInt64
    var dx: UInt32
    var scale: UInt32
    var lightInk: Bool
}

/// A glyph run placed once: per glyph its atlas entry (`.empty` for a glyph with no pixels) and its quad's x in pixels
/// (absolute, or from the raster origin's pixel), and from a raster origin its quad's y from that pixel too.
struct ListGlyphRun {
    /// Holds the display so its identifier (the key's) cannot name another display while the run is kept.
    let display: ListRowDisplay
    var entries: [ListGlyphAtlas.Entry] = []
    var x: [Float] = []
    var y: [Float] = []
}

// Glyphs: each run's atlas entries and pixel columns are worked out once and kept while the run is drawn frame after
// frame at the same phase (a list scrolling vertically, a row fading). Looking each glyph up in the atlas every frame
// was 46 of the 95 samples of `emit` in the n500 collapse on cmux19.
extension ListRenderer {
    /// A frame starts placing glyph runs: a run placed in another atlas generation names entries that are gone.
    func beginGlyphRuns() {
        guard glyphRunsGeneration != atlas.generation else { return }
        glyphRuns.removeAll(keepingCapacity: true)
        previousGlyphRuns.removeAll(keepingCapacity: true)
        glyphRunsGeneration = atlas.generation
    }

    /// A frame ends: the runs it drew are kept for the next one, the ones it did not draw are let go (and their
    /// displays with them).
    func endGlyphRuns() {
        swap(&glyphRuns, &previousGlyphRuns)
        glyphRuns.removeAll(keepingCapacity: true)
    }

    /// The run for `key`, from this frame or the last, else placed now by `make`.
    private func glyphRun(_ key: ListGlyphRunKey, make: () -> ListGlyphRun) -> ListGlyphRun {
        if let run = glyphRuns[key] {
            glyphRunHits += 1
            return run
        }
        if let run = previousGlyphRuns.removeValue(forKey: key) {
            glyphRunHits += 1
            glyphRuns[key] = run
            return run
        }
        glyphRunMisses += 1
        let run = make()
        glyphRuns[key] = run
        return run
    }

    func emitGlyphs(_ item: ListDrawItem, index: Int, display: ListRowDisplay, place: Placement, at it: ItemPlacement) {
        let color = Self.rgba(item.color, opacity: it.opacity)
        let lightInk = atlas.fontSmoothing && item.color.luminance > 0.5
        let range = item.glyphRange.clamped(to: 0..<display.glyphs.count)
        guard !range.isEmpty else { return }
        let s = place.s
        func append(_ origin: SIMD2<Float>, _ entry: ListGlyphAtlas.Entry) {
            var quad = ListQuad(origin: origin, size: SIMD2(Float(entry.width), Float(entry.height)) * s,
                                color: entry.color ? SIMD4(1, 1, 1, it.opacity) : color,
                                kind: entry.color ? .colorGlyph : .coverageGlyph)
            quad.uv = SIMD4(Float(entry.x), Float(entry.y), Float(entry.width), Float(entry.height))
            quad.clip = it.clip
            quad.fade = it.fade
            quads.append(quad)
        }
        guard s == 1 else {
            // A row scaling about its centre (a lift, a drop): its pens are not on pixels, and nothing is kept.
            for glyphIndex in range {
                let glyph = display.glyphs[glyphIndex]
                let pen = place.point(SIMD2(Float(item.frame.minX + glyph.x) + it.dx,
                                            Float(item.frame.minY) + glyph.y + it.dy))
                guard let entry = atlas.entry(font: glyph.font, glyph: glyph.glyph, subpixel: 0, lightInk: lightInk)
                else { continue }
                append(SIMD2(pen.x + Float(entry.left) * s, pen.y - Float(entry.top) * s), entry)
            }
            return
        }
        let raster = item.rasterOrigin
        let key = ListGlyphRunKey(display: ObjectIdentifier(display), item: index,
                                  originX: raster == nil ? place.originX.bitPattern : 0,
                                  dx: raster == nil ? it.dx.bitPattern : 0, scale: place.scale.bitPattern,
                                  lightInk: lightInk)
        let make: () -> ListGlyphRun = { [self] in
            if let raster {
                return placeRun(item, range: range, display: display, rasterOrigin: raster, scale: place.scaleX,
                                lightInk: lightInk)
            }
            return placeRun(item, range: range, display: display, originX: place.originX, dx: Double(it.dx),
                            scale: place.scaleX, lightInk: lightInk)
        }
        let run = index >= 0 ? glyphRun(key, make: make) : make()
        if let raster {
            // The text layer's bitmap where the row puts it: the glyphs sit at their pixels in it, as Core Animation
            // composites the layer.
            let base = place.point(SIMD2(Float(raster.x) + it.dx, Float(raster.y) + it.dy))
            for slot in run.entries.indices where run.entries[slot].width > 0 {
                append(base + SIMD2(run.x[slot], run.y[slot]), run.entries[slot])
            }
            return
        }
        for (slot, glyphIndex) in range.enumerated() where run.entries[slot].width > 0 {
            let entry = run.entries[slot]
            let baseline = place.point(SIMD2(0, Float(item.frame.minY) + display.glyphs[glyphIndex].y + it.dy)).y.rounded()
            append(SIMD2(run.x[slot], baseline - Float(entry.top)), entry)
        }
    }

    /// Pens from the glyph's absolute position on screen. The quarter pixel the pen falls in; the atlas draws each
    /// quarter as CoreGraphics' default text drawing draws any position inside it (ListGlyphAtlas.rasterize). Worked out
    /// in Double, in CoreGraphics' order (line origin plus glyph position, then the screen's scale), and on its grid of
    /// 1/1024 pixel: a pen 1/4096 pixel short of a pixel is drawn from that pixel, not the one before
    /// (ListRenderTests.textLandsOnThePlatformsPixelsAtEveryOffset sweeps every 1/128 pixel).
    private func placeRun(_ item: ListDrawItem, range: Range<Int>, display: ListRowDisplay, originX: Double, dx: Double,
                          scale: Double, lightInk: Bool) -> ListGlyphRun {
        var run = ListGlyphRun(display: display)
        run.entries.reserveCapacity(range.count)
        run.x.reserveCapacity(range.count)
        for glyphIndex in range {
            let glyph = display.glyphs[glyphIndex]
            let exact = (Double(item.frame.minX) + glyph.x + originX + dx) * scale
            let (whole, subpixel) = Self.pen(exact)
            let entry = atlas.entry(font: glyph.font, glyph: glyph.glyph, subpixel: subpixel, lightInk: lightInk) ?? .empty
            run.entries.append(entry)
            run.x.append(Float(whole) + Float(entry.left))
        }
        return run
    }

    /// Pens as Core Text puts them drawing the line into a text layer's own bitmap whose top-left is `rasterOrigin`:
    /// the line's pen rounded to a pixel of the bitmap, each glyph's position from there on the 1/1024 pixel grid, its
    /// quarter-pixel phase from that, and the baseline rounded to a pixel of the bitmap.
    private func placeRun(_ item: ListDrawItem, range: Range<Int>, display: ListRowDisplay, rasterOrigin: CGPoint,
                          scale: Double, lightInk: Bool) -> ListGlyphRun {
        var run = ListGlyphRun(display: display)
        run.entries.reserveCapacity(range.count)
        run.x.reserveCapacity(range.count)
        run.y.reserveCapacity(range.count)
        let penX = ((Double(item.frame.minX) - Double(rasterOrigin.x)) * scale).rounded()
        let penY = Double(item.frame.minY) - Double(rasterOrigin.y)
        for glyphIndex in range {
            let glyph = display.glyphs[glyphIndex]
            let (whole, subpixel) = Self.pen(penX + glyph.x * scale)
            let entry = atlas.entry(font: glyph.font, glyph: glyph.glyph, subpixel: subpixel, lightInk: lightInk) ?? .empty
            run.entries.append(entry)
            run.x.append(Float(whole) + Float(entry.left))
            run.y.append(Float(((penY + Double(glyph.y)) * scale).rounded()) - Float(entry.top))
        }
        return run
    }

    /// A pen at `x` pixels: the pixel it is drawn from and its quarter pixel, on CoreGraphics' 1/1024 pixel grid.
    static func pen(_ x: Double) -> (whole: Double, subpixel: Int) {
        let snapped = (x * penGrid).rounded() / penGrid
        let whole = snapped.rounded(.down)
        let steps = Double(ListGlyphAtlas.subpixelSteps)
        return (whole, min(ListGlyphAtlas.subpixelSteps - 1, Int(((snapped - whole) * steps).rounded(.down))))
    }
}
