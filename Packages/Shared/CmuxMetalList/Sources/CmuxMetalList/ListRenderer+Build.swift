import CmuxMetalListCore
import CoreGraphics
import simd

// Building a frame's quads: highlights, then each row's primitives placed for the row's motion and clipped to the
// row's clip, the host's marks between the rows in place and the lifted ones.
extension ListRenderer {
    func build(_ frame: ListFrame, scale: Float, pictures: ListPictures = .live) {
        self.pictures = pictures
        defer { self.pictures = .live }
        if case .live = pictures { atlas.beginFrame() }
        let generation = atlas.generation
        var kept = buildOnce(frame, scale: scale)
        // The atlas filled mid-frame and started over: entries placed before that point are stale.
        if atlas.generation != generation { kept = buildOnce(frame, scale: scale) }
        // A still frame placed only its time-driven items: the glyph runs the rest placed stay for the next whole frame.
        if !kept { endGlyphRuns() }
    }

    /// Builds the frame's quads; true when it kept the last still frame's and made only its time-driven items again.
    private func buildOnce(_ frame: ListFrame, scale: Float) -> Bool {
        let key = keepsStillQuads ? stillKey(frame, scale: scale) : nil
        reducedMotion = frame.reducedMotion
        if let key, key == still {
            framesKeptStill += 1
            quads.removeAll(keepingCapacity: true)
            quads.append(contentsOf: stillQuads)
            drawsContinuousCorners = stillDrawsContinuousCorners
            emitTimed(time: frame.time)
            // A still frame has no lifted row: its marks go over everything, as the whole frame's do.
            for mark in frame.marks { emitHighlight(mark, clip: nil, scale: scale) }
            return true
        }
        still = nil
        timed.removeAll(keepingCapacity: true)
        quads.removeAll(keepingCapacity: true)
        drawsContinuousCorners = false
        beginGlyphRuns()
        var rowClips: [String: SIMD4<Float>] = [:]
        for row in frame.rows { if let clip = row.clip { rowClips[row.id] = Self.pixels(clip, scale: scale) } }
        for placed in frame.highlights { emitHighlight(placed, clip: rowClips[placed.rowID], scale: scale) }
        // The host's marks go over the rows in place and under the lifted and landing rows, which come last.
        let firstLifted = frame.rows.firstIndex { $0.isLifted } ?? frame.rows.endIndex
        for (position, row) in frame.rows.enumerated() {
            if position == firstLifted { for mark in frame.marks { emitHighlight(mark, clip: nil, scale: scale) } }
            var place = Placement(row: row, scale: scale)
            for item in row.under {
                emit(item, index: -1, display: row.display, place: &place, override: nil, opacity: 1, time: frame.time)
            }
            for fading in row.fadingOut where fading.display.items.indices.contains(fading.item) {
                emit(fading.display.items[fading.item], index: fading.item, display: fading.display, place: &place,
                     override: fading.scale == 1 ? nil : ListPrimitiveOverride(scale: fading.scale),
                     opacity: Float(fading.opacity), time: frame.time)
            }
            for (index, item) in row.display.items.enumerated() {
                if item.tag != .none, row.hidden.contains(item.tag) { continue }
                let override = item.tag == .none ? nil : row.overrides[item.tag]
                // A still frame keeps its time-driven items apart, drawn last: nothing overlaps in a still frame.
                if key != nil, Self.isTimed(item) {
                    timed.append(Timed(item: item, index: index, display: row.display, place: place, override: override))
                    continue
                }
                emit(item, index: index, display: row.display, place: &place, override: override, opacity: 1,
                     time: frame.time)
            }
            if debugOverlay {
                var quad = ListQuad(origin: place.point(.zero), size: SIMD2(Float(row.display.key.width),
                                                                           Float(row.display.height)) * scale * place.s,
                                    color: SIMD4(0, 0, 0, 0), kind: .rect)
                quad.stroke = 1
                quad.strokeColor = row.isLifted ? SIMD4(0.2, 0.5, 1, 0.8) : row.index == nil ? SIMD4(1, 0.5, 0, 0.8)
                    : SIMD4(1, 0, 0.6, 0.5)
                quad.clip = place.clip
                quads.append(quad)
            }
        }
        if let key, !timed.isEmpty {
            still = key
            stillQuads = quads
            stillDrawsContinuousCorners = drawsContinuousCorners
            emitTimed(time: frame.time)
        }
        // With no lifted row the marks go last, over a working row's dots and shimmer too.
        if firstLifted == frame.rows.endIndex { for mark in frame.marks { emitHighlight(mark, clip: nil, scale: scale) } }
        return false
    }

    private func emitHighlight(_ placed: ListPlacedHighlight, clip: SIMD4<Float>?, scale: Float) {
        let h = placed.highlight
        var quad = ListQuad(origin: SIMD2(Float(h.frame.minX), Float(h.frame.minY)) * scale,
                            size: SIMD2(Float(h.frame.width), Float(h.frame.height)) * scale,
                            color: Self.rgba(h.fill, opacity: Float(placed.opacity)), kind: .rect)
        quad.radius = Float(h.radius) * scale
        quad.corners = cornerBits(.all, h.cornerCurve)
        if let stroke = h.stroke {
            quad.stroke = Float(stroke.width) * scale
            quad.strokeColor = Self.rgba(stroke.color, opacity: Float(placed.opacity))
        }
        if let clip { quad.clip = clip }
        quads.append(quad)
    }

    // MARK: Still frames (iOS: `keepsStillQuads`)

    /// A frame where nothing but time moved (rows, clips, highlights and the atlas as the last one's; no motion) differs
    /// from the last only in its time-driven items, a working row's dots and its shimmer: their quads are made again
    /// and the rest kept. A visible working row redraws the list every frame, and making every glyph's quad again
    /// cost the iPhone list about 1 ms of main thread a frame (2026-12-22, msb-ios-metal).
    struct Still: Equatable {
        struct Row: Equatable {
            var id: String
            var display: ObjectIdentifier
            var origin: CGPoint
            var opacity: CGFloat
            var scale: CGFloat
            var clip: CGRect?
        }
        struct Highlight: Equatable {
            var rowID: String
            var kind: ListHighlightKind
            var highlight: ListHighlight
            var opacity: CGFloat
        }
        var rows: [Row]
        var highlights: [Highlight]
        var marks: [Highlight]
        var scale: Float
        var reducedMotion: Bool
        var generation: Int
    }

    struct Timed {
        var item: ListDrawItem
        var index: Int
        var display: ListRowDisplay
        var place: Placement
        var override: ListPrimitiveOverride?
    }

    /// The frame's still key, or nil when something in it moves (a spring, a fade, a lifted row, a debug overlay).
    private func stillKey(_ frame: ListFrame, scale: Float) -> Still? {
        guard !debugOverlay else { return nil }
        var rows: [Still.Row] = []
        rows.reserveCapacity(frame.rows.count)
        for row in frame.rows {
            guard row.overrides.isEmpty, row.fadingOut.isEmpty, row.under.isEmpty, !row.isLifted else { return nil }
            rows.append(Still.Row(id: row.id, display: ObjectIdentifier(row.display), origin: row.origin,
                                  opacity: row.opacity, scale: row.scale, clip: row.clip))
        }
        func still(_ placed: ListPlacedHighlight) -> Still.Highlight {
            Still.Highlight(rowID: placed.rowID, kind: placed.kind, highlight: placed.highlight, opacity: placed.opacity)
        }
        return Still(rows: rows, highlights: frame.highlights.map(still), marks: frame.marks.map(still), scale: scale,
                     reducedMotion: frame.reducedMotion, generation: atlas.generation)
    }

    private static func isTimed(_ item: ListDrawItem) -> Bool { item.kind == .dots || (item.kind == .glyphs && item.period > 0) }

    private func emitTimed(time: Double) {
        for index in timed.indices {
            var place = timed[index].place
            emit(timed[index].item, index: timed[index].index, display: timed[index].display, place: &place,
                 override: timed[index].override, opacity: 1, time: time)
        }
    }

    /// A clip in viewport points as the shader's (minX, minY, maxX, maxY) in pixels.
    static func pixels(_ rect: CGRect, scale: Float) -> SIMD4<Float> {
        SIMD4(Float(rect.minX), Float(rect.minY), Float(rect.maxX), Float(rect.maxY)) * scale
    }

    /// The quad's `corners`: which are rounded, and the continuous curve's bit (the frame then binds the field).
    func cornerBits(_ corners: ListCorners, _ curve: ListCornerCurve) -> UInt32 {
        guard curve == .continuous else { return UInt32(corners.rawValue) }
        drawsContinuousCorners = true
        return UInt32(corners.rawValue) | ListQuad.continuousCorners
    }

    /// Row-to-pixel mapping: the row's origin, its scale about its centre, the screen's scale, its clip.
    struct Placement {
        var origin: SIMD2<Float>
        var center: SIMD2<Float>
        var s: Float
        var scale: Float
        var opacity: Float
        /// The row's x and the screen's scale in Double, for text pens (`penX`).
        var originX: Double
        var scaleX: Double
        /// The row's clip in pixels (`ListVisibleRow.clip`), every primitive's clip is within it.
        var clip: SIMD4<Float>

        init(row: ListVisibleRow, scale: Float) {
            origin = SIMD2(Float(row.origin.x), Float(row.origin.y))
            originX = Double(row.origin.x)
            scaleX = Double(scale)
            center = SIMD2(Float(row.display.key.width), Float(row.display.height)) * 0.5
            s = Float(row.scale)
            self.scale = scale
            opacity = Float(row.opacity)
            clip = row.clip.map { ListRenderer.pixels($0, scale: scale) } ?? ListQuad.noClip
        }

        /// A row-local point in pixels.
        @inline(__always)
        func point(_ p: SIMD2<Float>) -> SIMD2<Float> { (origin + center + (p - center) * s) * scale }
    }

    /// What every quad of one primitive shares: its offset, opacity, clip and fade.
    struct ItemPlacement {
        var dx: Float
        var dy: Float
        var opacity: Float
        var clip: SIMD4<Float>
        var fade: SIMD2<Float>
    }

    /// `item` (the `index`th of `display`'s items, or -1 for one that is not) as quads.
    func emit(_ item: ListDrawItem, index: Int, display: ListRowDisplay, place: inout Placement,
              override: ListPrimitiveOverride?, opacity extra: Float, time: Double) {
        // Primitives that move on their own draw as plain ones placed for this frame's time.
        if item.kind == .dots {
            for dot in Self.dots(item, time: time, reducedMotion: reducedMotion) {
                emit(dot, index: -1, display: display, place: &place, override: override, opacity: extra, time: time)
            }
            return
        }
        if item.kind == .glyphs, item.period > 0 {
            guard !reducedMotion else { return }
            // The halves draw the run's glyphs where it does: the same placed run.
            for half in Self.shimmer(item, time: time) {
                emit(half, index: index, display: display, place: &place, override: override, opacity: extra, time: time)
            }
            return
        }
        let dx = Float(override?.dx ?? 0), dy = Float(override?.dy ?? 0)
        let opacity = place.opacity * Float(item.opacity) * Float(override?.opacity ?? 1) * extra
        guard opacity > 0.001 else { return }
        let scale = place.scale, s = place.s
        let rotation = Float(item.rotation + (override?.rotation ?? 0))
        let topLeft = place.point(SIMD2(Float(item.frame.minX) + dx, Float(item.frame.minY) + dy))
        let size = SIMD2(Float(item.frame.width), Float(item.frame.height)) * scale * s
        var clip = place.clip
        if let c = item.clip {
            let a = place.point(SIMD2(Float(c.minX) + dx, Float(c.minY) + dy))
            let b = place.point(SIMD2(Float(c.maxX) + dx, Float(c.maxY) + dy))
            clip = ListQuad.intersect(SIMD4(a.x, a.y, b.x, b.y), place.clip)
        }
        var fade = SIMD2<Float>.zero
        if let f = item.fade {
            let from = place.point(SIMD2(Float(f.lowerBound) + dx, 0)).x
            let to = place.point(SIMD2(Float(f.upperBound) + dx, 0)).x
            fade = item.fadeReversed ? SIMD2(to, from) : SIMD2(from, to)
        }
        func finish(_ quad: inout ListQuad) {
            quad.clip = clip
            quad.fade = fade
            quads.append(quad)
        }
        switch item.kind {
        case .rect:
            var quad = ListQuad(origin: topLeft, size: size, color: Self.rgba(item.color, opacity: opacity), kind: .rect)
            quad.radius = Float(item.radius) * scale * s
            quad.corners = cornerBits(item.corners, item.cornerCurve)
            quad.rotation = rotation
            if let stroke = item.stroke {
                quad.stroke = Float(stroke.width) * scale * s
                quad.strokeColor = Self.rgba(stroke.color, opacity: opacity)
            }
            finish(&quad)
        case .shadow:
            let blur = Float(item.blur) * scale * s
            var quad = ListQuad(origin: topLeft - blur, size: size + 2 * blur,
                                color: Self.rgba(item.color, opacity: opacity), kind: .shadow)
            quad.radius = Float(item.radius) * scale * s
            quad.corners = cornerBits(.all, item.cornerCurve)
            quad.param0 = blur
            finish(&quad)
        case .dots:
            return
        case .spinner:
            var quad = ListQuad(origin: topLeft, size: size, color: Self.rgba(item.color, opacity: opacity), kind: .spinner)
            let period = max(0.05, Double(item.period))
            let turn = (time / period).truncatingRemainder(dividingBy: 1)
            quad.rotation = rotation + Float(turn * 2 * .pi)
            quad.param0 = Float(item.lineWidth) * scale * s
            quad.param1 = Float(item.sweep)
            finish(&quad)
        case .symbol:
            guard let symbol = item.symbol, let entry = atlas.symbol(symbol, source: symbolImage) else { return }
            let center = topLeft + size / 2
            let entrySize = SIMD2(Float(entry.width), Float(entry.height)) * s * Float(override?.scale ?? 1)
            var origin = center - entrySize / 2
            if s == 1 { origin = origin.rounded(.toNearestOrAwayFromZero) }
            var quad = ListQuad(origin: origin, size: entrySize, color: Self.rgba(item.color, opacity: opacity), kind: .mask)
            quad.uv = SIMD4(Float(entry.x), Float(entry.y), Float(entry.width), Float(entry.height))
            quad.rotation = rotation
            finish(&quad)
        case .image:
            guard let key = item.imageKey, let entry = atlas.image(key, host: hostImage(key)) else { return }
            var quad = ListQuad(origin: topLeft, size: size, color: SIMD4(1, 1, 1, opacity), kind: .image)
            quad.uv = SIMD4(Float(entry.x), Float(entry.y), Float(entry.width), Float(entry.height))
            quad.radius = Float(item.radius) * scale * s
            quad.corners = cornerBits(item.corners, item.cornerCurve)
            quad.rotation = rotation
            finish(&quad)
        case .glyphs:
            emitGlyphs(item, index: index, display: display, place: place,
                       at: ItemPlacement(dx: dx, dy: dy, opacity: opacity, clip: clip, fade: fade))
        }
    }

    /// A host image for this frame: asked of the host side on the main thread, or what the main thread resolved.
    private func hostImage(_ key: String) -> ListHostImage? {
        switch pictures {
        case .live: atlas.hostImage(key)
        case .resolved(let resolved): resolved.images[key]
        }
    }

    /// A symbol's image for this frame, when the atlas does not hold its mask.
    private func symbolImage(_ symbol: ListSymbol, _ scale: CGFloat) -> CGImage? {
        switch pictures {
        case .live: atlas.symbolSource?(symbol, scale)
        case .resolved(let resolved): resolved.symbols[symbol]
        }
    }
}
