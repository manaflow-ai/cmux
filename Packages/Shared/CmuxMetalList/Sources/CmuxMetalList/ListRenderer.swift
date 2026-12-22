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
    /// The drawables handed out and not on screen yet: a frame waits a tick when every one is in use (`ListSurface`).
    let drawables = ListDrawableGate()
    /// Draws row bounds and marks rows laid out on the main thread this frame (`CMUX_METAL_LIST_DEBUG=1`).
    var debugOverlay = false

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
        let drawables = drawables
        drawables.took(now: encoded)
        let quadCount = quads.count
        #if targetEnvironment(simulator)
        let recordsPresent = active
        #endif
        commands.addCompletedHandler { buffer in
            stats.recordGPU((buffer.gpuEndTime - buffer.gpuStartTime) * 1000)
            #if targetEnvironment(simulator)
            // The simulator's drawables have no present callback: the GPU's end time stands in.
            if recordsPresent { stats.recordPresented(buffer.gpuEndTime) }
            drawables.shown()
            #endif
            semaphore.signal()
        }
        #if !targetEnvironment(simulator)
        drawable.addPresentedHandler { shown in
            if active { stats.recordPresented(shown.presentedTime) }
            drawables.shown()
        }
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

    /// Where CoreGraphics puts a glyph's pen before it picks the glyph's pixel: the nearest 1/64 pixel.
    static let penGrid = 64.0

    @inline(__always)
    static func rgba(_ color: ListColor, opacity: Float) -> SIMD4<Float> {
        SIMD4(color.r, color.g, color.b, color.a * opacity)
    }
}
