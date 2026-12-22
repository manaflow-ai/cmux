// Source: CmuxMetalTranscript/Sources/CmuxMetalTranscript/TranscriptRenderer.swift (feat-cmux-next-metal-transcript):
// the same triple-buffered instanced draw and present path; here building quads from a ListFrame (row and
// primitive motion, clips and fades) with one draw call for the whole list. Dedupe into one shared package later.
import CmuxMetalListCore
import CoreGraphics
import Metal
import QuartzCore
import simd

/// Draws a `ListFrame` into a CAMetalLayer (or an offscreen texture): every highlight, rectangle, glyph, symbol,
/// image, shadow and spinner of the visible rows in one instanced draw. A frame's CPU work is placing each
/// visible primitive and an atlas lookup per glyph; layout happened before (and is cached per row).
final class ListRenderer {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    let atlas: ListGlyphAtlas
    private var buffers: [MTLBuffer] = []
    private var bufferIndex = 0
    private let inFlight = DispatchSemaphore(value: 3)
    private(set) var quads: [ListQuad] = []
    /// The clear colour; nil clears to transparent (a list over a translucent sidebar material).
    var background: ListColor?
    let stats = ListFrameStats()
    /// Draws row bounds and marks rows laid out on the main thread this frame (`CMUX_METAL_LIST_DEBUG=1`).
    var debugOverlay = false
    /// The frame's Reduce Motion: dots hold still and breathe, shimmers do not draw.
    private var reducedMotion = false

    /// A frame where nothing but time moved (rows, highlights and the atlas as the last one's; no motion) differs
    /// from the last only in its time-driven items, a working row's dots and its shimmer: their quads are made again
    /// and the rest kept. A visible working row redraws the list every frame, and making every glyph's quad again
    /// cost the iPhone list about 1 ms of main thread a frame (2026-12-22).
    private struct Still: Equatable {
        struct Row: Equatable {
            var id: String
            var display: ObjectIdentifier
            var origin: CGPoint
            var opacity: CGFloat
            var scale: CGFloat
        }
        struct Highlight: Equatable {
            var rowID: String
            var kind: ListHighlightKind
            var highlight: ListHighlight
            var opacity: CGFloat
        }
        var rows: [Row]
        var highlights: [Highlight]
        var scale: Float
        var reducedMotion: Bool
        var generation: Int
    }
    private struct Timed {
        var item: ListDrawItem
        var display: ListRowDisplay
        var place: Placement
        var override: ListPrimitiveOverride?
    }
    private var still: Still?
    private var stillQuads: [ListQuad] = []
    private var timed: [Timed] = []
    /// Frames whose static quads were kept (tests).
    private(set) var framesKeptStill = 0

    /// The frame's still key, or nil when something in it moves (a spring, a fade, a lifted row, a debug overlay).
    private func stillKey(_ frame: ListFrame, scale: Float) -> Still? {
        guard !debugOverlay else { return nil }
        var rows: [Still.Row] = []
        rows.reserveCapacity(frame.rows.count)
        for row in frame.rows {
            guard row.overrides.isEmpty, row.fadingOut.isEmpty, row.under.isEmpty, !row.isLifted else { return nil }
            rows.append(Still.Row(id: row.id, display: ObjectIdentifier(row.display), origin: row.origin,
                                  opacity: row.opacity, scale: row.scale))
        }
        let highlights = frame.highlights.map {
            Still.Highlight(rowID: $0.rowID, kind: $0.kind, highlight: $0.highlight, opacity: $0.opacity)
        }
        return Still(rows: rows, highlights: highlights, scale: scale, reducedMotion: frame.reducedMotion,
                     generation: atlas.generation)
    }

    private static func isTimed(_ item: ListDrawItem) -> Bool { item.kind == .dots || (item.kind == .glyphs && item.period > 0) }

    init?(fonts: ListFontRegistry, scale: CGFloat, device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        guard let device, let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        do {
            let library = try device.makeLibrary(source: ListShaders.source, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "list_vertex")
            descriptor.fragmentFunction = library.makeFunction(name: "list_fragment")
            guard let attachment = descriptor.colorAttachments[0] else { return nil }
            attachment.pixelFormat = .bgra8Unorm
            attachment.isBlendingEnabled = true
            attachment.rgbBlendOperation = .add
            attachment.alphaBlendOperation = .add
            attachment.sourceRGBBlendFactor = .one
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            return nil
        }
        guard let atlas = ListGlyphAtlas(device: device, fonts: fonts, scale: scale) else { return nil }
        self.atlas = atlas
    }

    func configure(_ layer: CAMetalLayer) {
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = background.map { $0.a >= 1 } ?? false
        layer.maximumDrawableCount = 3
        #if os(macOS)
        layer.displaySyncEnabled = true
        #endif
    }

    // MARK: Frames

    /// Builds and presents one frame. Returns false when no drawable was available (the frame is skipped).
    @discardableResult
    func draw(_ frame: ListFrame, layer: CAMetalLayer, scale: CGFloat, started: CFTimeInterval, active: Bool) -> Bool {
        if scale != atlas.scale { atlas.reset(scale: scale) }
        build(frame, scale: Float(scale))
        inFlight.wait()
        guard let drawable = layer.nextDrawable(), let commands = queue.makeCommandBuffer() else {
            inFlight.signal()
            return false
        }
        guard encode(into: drawable.texture, commands: commands) else {
            inFlight.signal()
            return false
        }
        let encoded = CACurrentMediaTime()
        let stats = stats
        let semaphore = inFlight
        let quadCount = quads.count
        #if targetEnvironment(simulator)
        let recordsPresent = active
        #endif
        commands.addCompletedHandler { buffer in
            stats.recordGPU((buffer.gpuEndTime - buffer.gpuStartTime) * 1000)
            #if targetEnvironment(simulator)
            // The simulator's drawables have no present callback: the GPU's end time stands in.
            if recordsPresent { stats.recordPresented(buffer.gpuEndTime) }
            #endif
            semaphore.signal()
        }
        #if !targetEnvironment(simulator)
        if active { drawable.addPresentedHandler { stats.recordPresented($0.presentedTime) } }
        #endif
        commands.present(drawable)
        commands.commit()
        stats.recordFrame(started: started, cpuMs: (encoded - started) * 1000, frame: frame, quads: quadCount)
        return true
    }

    /// Renders a frame into a new texture and waits for the GPU (tests, context-menu previews).
    func renderOffscreen(_ frame: ListFrame, pixelWidth: Int, pixelHeight: Int, scale: CGFloat) -> MTLTexture? {
        if scale != atlas.scale { atlas.reset(scale: scale) }
        build(frame, scale: Float(scale))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: max(1, pixelWidth),
                                                                  height: max(1, pixelHeight), mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        #if os(macOS)
        descriptor.storageMode = device.hasUnifiedMemory ? .shared : .managed
        #else
        descriptor.storageMode = .shared
        #endif
        guard let texture = device.makeTexture(descriptor: descriptor), let commands = queue.makeCommandBuffer() else {
            return nil
        }
        inFlight.wait()
        defer { inFlight.signal() }
        guard encode(into: texture, commands: commands) else { return nil }
        #if os(macOS)
        if texture.storageMode == .managed, let blit = commands.makeBlitCommandEncoder() {
            blit.synchronize(resource: texture)
            blit.endEncoding()
        }
        #endif
        commands.commit()
        commands.waitUntilCompleted()
        return texture
    }

    private func encode(into texture: MTLTexture, commands: MTLCommandBuffer) -> Bool {
        guard let buffer = instanceBuffer(count: quads.count) else { return false }
        if !quads.isEmpty {
            quads.withUnsafeBytes { raw in
                if let base = raw.baseAddress { buffer.contents().copyMemory(from: base, byteCount: raw.count) }
            }
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        let clear = background ?? .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: Double(clear.r * clear.a), green: Double(clear.g * clear.a),
                                                            blue: Double(clear.b * clear.a), alpha: Double(clear.a))
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return false }
        var viewport = SIMD2<Float>(Float(texture.width), Float(texture.height))
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(buffer, offset: 0, index: 0)
        encoder.setVertexBytes(&viewport, length: MemoryLayout<SIMD2<Float>>.size, index: 1)
        encoder.setFragmentTexture(atlas.mono, index: 0)
        encoder.setFragmentTexture(atlas.color, index: 1)
        if !quads.isEmpty {
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: quads.count)
        }
        encoder.endEncoding()
        return true
    }

    /// The next of three instance buffers, grown to hold `count` quads.
    private func instanceBuffer(count: Int) -> MTLBuffer? {
        let bytes = max(1, count) * MemoryLayout<ListQuad>.stride
        if buffers.count < 3 {
            guard let buffer = device.makeBuffer(length: max(bytes, 128 * 1024), options: .storageModeShared) else {
                return nil
            }
            buffers.append(buffer)
            bufferIndex = buffers.count - 1
            return buffer
        }
        bufferIndex = (bufferIndex + 1) % buffers.count
        if buffers[bufferIndex].length < bytes {
            guard let grown = device.makeBuffer(length: bytes * 2, options: .storageModeShared) else { return nil }
            buffers[bufferIndex] = grown
        }
        return buffers[bufferIndex]
    }

    // MARK: Building quads

    func build(_ frame: ListFrame, scale: Float) {
        atlas.beginFrame()
        let generation = atlas.generation
        buildOnce(frame, scale: scale)
        // The atlas filled mid-frame and started over: entries placed before that point are stale.
        if atlas.generation != generation { buildOnce(frame, scale: scale) }
    }

    private func buildOnce(_ frame: ListFrame, scale: Float) {
        let key = stillKey(frame, scale: scale)
        reducedMotion = frame.reducedMotion
        if let key, key == still {
            framesKeptStill += 1
            quads.removeAll(keepingCapacity: true)
            quads.append(contentsOf: stillQuads)
            emitTimed(time: frame.time)
            return
        }
        still = nil
        timed.removeAll(keepingCapacity: true)
        quads.removeAll(keepingCapacity: true)
        for placed in frame.highlights {
            let h = placed.highlight
            var quad = ListQuad(origin: SIMD2(Float(h.frame.minX), Float(h.frame.minY)) * scale,
                                size: SIMD2(Float(h.frame.width), Float(h.frame.height)) * scale,
                                color: Self.rgba(h.fill, opacity: Float(placed.opacity)), kind: .rect)
            quad.radius = Float(h.radius) * scale
            if let stroke = h.stroke {
                quad.stroke = Float(stroke.width) * scale
                quad.strokeColor = Self.rgba(stroke.color, opacity: Float(placed.opacity))
            }
            quads.append(quad)
        }
        for row in frame.rows {
            var place = Placement(row: row, scale: scale)
            for item in row.under { emit(item, display: row.display, place: &place, override: nil, opacity: 1, time: frame.time) }
            for fading in row.fadingOut where fading.display.items.indices.contains(fading.item) {
                emit(fading.display.items[fading.item], display: fading.display, place: &place, override: nil,
                     opacity: Float(fading.opacity), time: frame.time)
            }
            for item in row.display.items {
                if item.tag != .none, row.hidden.contains(item.tag) { continue }
                let override = item.tag == .none ? nil : row.overrides[item.tag]
                // A still frame keeps its time-driven items apart, drawn last: nothing overlaps in a still frame.
                if key != nil, Self.isTimed(item) {
                    timed.append(Timed(item: item, display: row.display, place: place, override: override))
                    continue
                }
                emit(item, display: row.display, place: &place, override: override, opacity: 1, time: frame.time)
            }
            if debugOverlay {
                var quad = ListQuad(origin: place.point(.zero), size: SIMD2(Float(row.display.key.width),
                                                                           Float(row.display.height)) * scale * place.s,
                                    color: SIMD4(0, 0, 0, 0), kind: .rect)
                quad.stroke = 1
                quad.strokeColor = row.isLifted ? SIMD4(0.2, 0.5, 1, 0.8) : row.index == nil ? SIMD4(1, 0.5, 0, 0.8)
                    : SIMD4(1, 0, 0.6, 0.5)
                quads.append(quad)
            }
        }
        if let key, !timed.isEmpty {
            still = key
            stillQuads = quads
            emitTimed(time: frame.time)
        }
    }

    private func emitTimed(time: Double) {
        for index in timed.indices {
            var place = timed[index].place
            emit(timed[index].item, display: timed[index].display, place: &place, override: timed[index].override, opacity: 1,
                 time: time)
        }
    }

    /// Row-to-pixel mapping: the row's origin, its scale about its centre, the screen's scale.
    struct Placement {
        var origin: SIMD2<Float>
        var center: SIMD2<Float>
        var s: Float
        var scale: Float
        var opacity: Float
        /// The row's x and the screen's scale in Double, for text pens (`penX`).
        var originX: Double
        var scaleX: Double

        init(row: ListVisibleRow, scale: Float) {
            origin = SIMD2(Float(row.origin.x), Float(row.origin.y))
            originX = Double(row.origin.x)
            scaleX = Double(scale)
            center = SIMD2(Float(row.display.key.width), Float(row.display.height)) * 0.5
            s = Float(row.scale)
            self.scale = scale
            opacity = Float(row.opacity)
        }

        /// A row-local point in pixels.
        @inline(__always)
        func point(_ p: SIMD2<Float>) -> SIMD2<Float> { (origin + center + (p - center) * s) * scale }
    }

    private func emit(_ item: ListDrawItem, display: ListRowDisplay, place: inout Placement,
                      override: ListPrimitiveOverride?, opacity extra: Float, time: Double) {
        // Primitives that move on their own draw as plain ones placed for this frame's time.
        if item.kind == .dots {
            for dot in Self.dots(item, time: time, reducedMotion: reducedMotion) {
                emit(dot, display: display, place: &place, override: override, opacity: extra, time: time)
            }
            return
        }
        if item.kind == .glyphs, item.period > 0 {
            guard !reducedMotion else { return }
            for half in Self.shimmer(item, time: time) {
                emit(half, display: display, place: &place, override: override, opacity: extra, time: time)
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
        var clip = ListQuad.noClip
        if let c = item.clip {
            let a = place.point(SIMD2(Float(c.minX) + dx, Float(c.minY) + dy))
            let b = place.point(SIMD2(Float(c.maxX) + dx, Float(c.maxY) + dy))
            clip = SIMD4(a.x, a.y, b.x, b.y)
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
            quad.corners = UInt32(item.corners.rawValue)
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
            guard let symbol = item.symbol, let entry = atlas.symbol(symbol) else { return }
            let center = topLeft + size / 2
            let entrySize = SIMD2(Float(entry.width), Float(entry.height)) * s
            var origin = center - entrySize / 2
            if s == 1 { origin = origin.rounded(.toNearestOrAwayFromZero) }
            var quad = ListQuad(origin: origin, size: entrySize, color: Self.rgba(item.color, opacity: opacity), kind: .mask)
            quad.uv = SIMD4(Float(entry.x), Float(entry.y), Float(entry.width), Float(entry.height))
            quad.rotation = rotation
            finish(&quad)
        case .image:
            guard let key = item.imageKey, let entry = atlas.image(key) else { return }
            var quad = ListQuad(origin: topLeft, size: size, color: SIMD4(1, 1, 1, opacity), kind: .image)
            quad.uv = SIMD4(Float(entry.x), Float(entry.y), Float(entry.width), Float(entry.height))
            quad.radius = Float(item.radius) * scale * s
            quad.corners = UInt32(item.corners.rawValue)
            quad.rotation = rotation
            finish(&quad)
        case .glyphs:
            let color = Self.rgba(item.color, opacity: opacity)
            let lightInk = atlas.fontSmoothing && item.color.luminance > 0.5
            let steps = Float(ListGlyphAtlas.subpixelSteps)
            let range = item.glyphRange.clamped(to: 0..<display.glyphs.count)
            for index in range {
                let glyph = display.glyphs[index]
                let pen = place.point(SIMD2(Float(item.frame.minX + glyph.x) + dx, Float(item.frame.minY) + glyph.y + dy))
                // The quarter pixel the pen falls in; the atlas draws each quarter as CoreGraphics' default text
                // drawing draws any position inside it (ListGlyphAtlas.rasterize). Worked out in Double, in
                // CoreGraphics' order (line origin plus glyph position, then the screen's scale), and on its grid of
                // 1/64 pixel: a pen 1/1024 pixel short of a pixel is drawn from that pixel, not the one before
                // (ListRenderTests.textLandsOnThePlatformsPixelsAtEveryOffset sweeps every 1/128 pixel).
                var whole = pen.x
                var subpixel = 0
                if s == 1 {
                    let exact = (Double(item.frame.minX) + glyph.x + place.originX + Double(dx)) * place.scaleX
                    let x = (exact * Self.penGrid).rounded() / Self.penGrid
                    let floorX = x.rounded(.down)
                    whole = Float(floorX)
                    subpixel = min(ListGlyphAtlas.subpixelSteps - 1, Int(((x - floorX) * Double(steps)).rounded(.down)))
                }
                guard let entry = atlas.entry(font: glyph.font, glyph: glyph.glyph, subpixel: subpixel,
                                              lightInk: lightInk) else { continue }
                let baseline = s == 1 ? pen.y.rounded() : pen.y
                let left = s == 1 ? whole : pen.x
                var quad = ListQuad(origin: SIMD2(left + Float(entry.left) * s, baseline - Float(entry.top) * s),
                                    size: SIMD2(Float(entry.width), Float(entry.height)) * s,
                                    color: entry.color ? SIMD4(1, 1, 1, opacity) : color,
                                    kind: entry.color ? .colorGlyph : .coverageGlyph)
                quad.uv = SIMD4(Float(entry.x), Float(entry.y), Float(entry.width), Float(entry.height))
                finish(&quad)
            }
        }
    }

    // MARK: Primitives that move on their own

    /// Unix time minus media time, read once: the phase of dots and shimmers comes from the wall clock, as
    /// CmuxSpinner's and the cells' shimmer do, so every row's are in step.
    private static let epoch = Date().timeIntervalSince1970 - CACurrentMediaTime()

    /// Where in its cycle a loop of `period` seconds is at media time `time`, 0..<1.
    static func phase(_ time: Double, period: Double) -> Double {
        let p = max(0.05, period)
        let t = ((time + epoch) / p).truncatingRemainder(dividingBy: 1)
        return t < 0 ? t + 1 : t
    }

    /// CmuxSpinner's `.dots` at `item.frame` (its side the frame's shorter one) for `time`: three discs `max(2.5,
    /// side / 5)` across with gaps of 3/4 of one; each rises from 28% to full ink and from 86% to full size by 28% of
    /// the cycle, falls back by 62%, then rests, the next a sixth of a cycle later. Reduce Motion: the rest frame
    /// (ink 100, 70, 40%) breathing to 45% and back once per 2 s.
    static func dots(_ item: ListDrawItem, time: Double, reducedMotion: Bool) -> [ListDrawItem] {
        let side = min(item.frame.width, item.frame.height)
        let d = max(2.5, side * 0.2)
        let gap = d * 0.75
        let left = item.frame.midX - (3 * d + 2 * gap) / 2
        let cycle = Double(item.period)
        let breathe = reducedMotion ? 1 - 0.55 * easeInOut(1 - abs(1 - 2 * phase(time, period: cycle / 0.7))) : 1
        return (0..<3).map { index in
            var ink: Double, size: Double
            if reducedMotion {
                ink = max(0, 1 - 0.3 * Double(index)) * breathe
                size = 1
            } else {
                let t = phase(time - Double(index) * cycle / 6, period: cycle)
                ink = keyframe(t, values: [0.28, 1, 0.28, 0.28], times: [0, 0.28, 0.62, 1])
                size = keyframe(t, values: [0.86, 1, 0.86, 0.86], times: [0, 0.28, 0.62, 1])
            }
            let w = d * CGFloat(size)
            let center = CGPoint(x: left + CGFloat(index) * (d + gap) + d / 2, y: item.frame.midY)
            var dot = ListDrawItem(kind: .rect, frame: CGRect(x: center.x - w / 2, y: center.y - w / 2, width: w, height: w),
                                   color: item.color)
            dot.radius = w / 2
            dot.opacity = item.opacity * CGFloat(ink)
            return dot
        }
    }

    /// The shimmer over a glyph run at `time`: the run again, seen through a band `max(40% of the line, 30 pt)` wide
    /// whose middle is full ink and whose edges fade to nothing, its leading edge going from 40% of the line before
    /// it to its trailing end once per `item.period` (`ShimmerHighlightView`). Two halves: each a clip and a fade.
    static func shimmer(_ item: ListDrawItem, time: Double) -> [ListDrawItem] {
        let width = item.frame.width
        guard width > 0 else { return [] }
        let band = max(width * 0.4, 30)
        let start = item.frame.minX - width * 0.4 + CGFloat(phase(time, period: Double(item.period))) * width * 1.4
        let middle = start + band / 2, end = start + band
        var leading = item, trailing = item
        leading.period = 0
        trailing.period = 0
        leading.clip = CGRect(x: start, y: -100_000, width: band / 2, height: 200_000)
        leading.fade = start...middle
        leading.fadeReversed = true
        trailing.clip = CGRect(x: middle, y: -100_000, width: end - middle, height: 200_000)
        trailing.fade = middle...end
        return [leading, trailing]
    }

    /// A keyframed value at `t` (0...1), eased in and out between keys (CAKeyframeAnimation with easeInEaseOut).
    static func keyframe(_ t: Double, values: [Double], times: [Double]) -> Double {
        for index in 1..<times.count where t <= times[index] {
            let span = times[index] - times[index - 1]
            let local = span > 0 ? (t - times[index - 1]) / span : 1
            return values[index - 1] + (values[index] - values[index - 1]) * easeInOut(local)
        }
        return values.last ?? 0
    }

    /// `CAMediaTimingFunction(name: .easeInEaseOut)`: the cubic Bezier (0.42, 0), (0.58, 1).
    static func easeInOut(_ x: Double) -> Double {
        let x = min(1, max(0, x))
        func bezier(_ t: Double, _ a: Double, _ b: Double) -> Double {
            let u = 1 - t
            return 3 * u * u * t * a + 3 * u * t * t * b + t * t * t
        }
        var lo = 0.0, hi = 1.0
        for _ in 0..<24 {
            let mid = (lo + hi) / 2
            if bezier(mid, 0.42, 0.58) < x { lo = mid } else { hi = mid }
        }
        return bezier((lo + hi) / 2, 0, 1)
    }

    /// Where CoreGraphics puts a glyph's pen before it picks the glyph's pixel: the nearest 1/64 pixel.
    static let penGrid = 64.0

    @inline(__always)
    static func rgba(_ color: ListColor, opacity: Float) -> SIMD4<Float> {
        SIMD4(color.r, color.g, color.b, color.a * opacity)
    }
}
