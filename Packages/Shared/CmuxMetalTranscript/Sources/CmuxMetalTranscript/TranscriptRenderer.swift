import CmuxMetalTranscriptCore
import CoreGraphics
import Metal
import MetalKit
import QuartzCore
import simd

/// One quad, as the shader reads it (96 bytes; `TranscriptShaders.Instance`).
struct QuadInstance {
    var origin: SIMD2<Float>
    var size: SIMD2<Float>
    var uv: SIMD4<Float>
    var color: SIMD4<Float>
    var radius: Float
    var corners: UInt32
    var kind: UInt32
    var stroke: Float = 0
    var strokeColor: SIMD4<Float> = .zero
    /// The sideways box it scrolls in (``TranscriptRenderer/scrolled(_:scale:)``); zero: none.
    var clip: SIMD4<Float> = .zero
}

/// Draws a viewport's visible blocks into a CAMetalLayer: one instanced draw for every rectangle and glyph, one
/// more per visible image. The CPU work of a frame is a copy of cached glyph positions plus an atlas lookup each.
final class TranscriptRenderer {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    let atlas: GlyphAtlas
    private var buffers: [MTLBuffer] = []
    private var bufferIndex = 0
    private let inFlight = DispatchSemaphore(value: 3)
    private(set) var instances: [QuadInstance] = []
    private var imageQuads: [(QuadInstance, MTLTexture)] = []
    private let emptyTexture: MTLTexture
    private let textureLoader: MTKTextureLoader
    private var imageTextures: [String: MTLTexture] = [:]

    /// The normalized part of `texture` that fills `frame` keeping its aspect, centered (CSS `object-fit: cover`).
    static func coverCrop(texture: MTLTexture, frame: CGRect) -> SIMD4<Float> {
        guard texture.width > 0, texture.height > 0, frame.width > 0, frame.height > 0 else { return .zero }
        let imageAspect = Float(texture.width) / Float(texture.height)
        let frameAspect = Float(frame.width / frame.height)
        if imageAspect > frameAspect {
            let width = frameAspect / imageAspect
            return SIMD4((1 - width) / 2, 0, width, 1)
        }
        let height = imageAspect / frameAspect
        return SIMD4(0, (1 - height) / 2, 1, height)
    }

    /// Frees the textures of images no longer in the transcript.
    func pruneImages(keeping ids: Set<String>) {
        imageTextures = imageTextures.filter { ids.contains($0.key) }
    }

    var palette = TranscriptPalette.light
    let stats = FrameStats()

    init?(fonts: TranscriptFonts, scale: CGFloat) {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        do {
            let library = try device.makeLibrary(source: TranscriptShaders.source, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "transcript_vertex")
            descriptor.fragmentFunction = library.makeFunction(name: "transcript_fragment")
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
        let emptyDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1,
                                                                       mipmapped: false)
        guard let atlas = GlyphAtlas(device: device, fonts: fonts, scale: scale),
              let emptyTexture = device.makeTexture(descriptor: emptyDescriptor) else { return nil }
        self.atlas = atlas
        self.emptyTexture = emptyTexture
        textureLoader = MTKTextureLoader(device: device)
    }

    func configure(_ layer: CAMetalLayer) {
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.maximumDrawableCount = 3
        #if os(macOS)
        layer.displaySyncEnabled = true
        #endif
    }

    /// Images by item id (the host's loader); a missing one draws as its placeholder.
    func setImage(_ image: CGImage?, for id: String) {
        guard let image else { imageTextures[id] = nil; return }
        imageTextures[id] = try? textureLoader.newTexture(cgImage: image, options: [.SRGB: false])
    }

    struct Overlay {
        var selection: TranscriptSelection?
        /// The control under the pointer, and whether it is held down (its hover or pressed fill).
        var control: TranscriptControlRef?
        var controlPressed = false
        /// The item under the pointer: its icons that reveal on hover draw.
        var hoveredItem: Int?
        var scrollIndicator: CGRect?
        /// Points to move every block down by (the phone's rubber band).
        var shift: Float = 0
    }

    /// Builds and presents one frame. Returns false when no drawable was available.
    @discardableResult
    func draw(layer: CAMetalLayer, viewport: TranscriptViewport, overlay: Overlay, active: Bool) -> Bool {
        let started = CACurrentMediaTime()
        viewport.scale = Double(layer.contentsScale)
        let (visible, syncLayouts) = viewport.frame()
        let layoutDone = CACurrentMediaTime()
        let scale = Float(layer.contentsScale)
        if CGFloat(scale) != atlas.scale { atlas.reset(scale: CGFloat(scale)) }
        let bg = palette.background
        atlas.setLightText(0.2126 * bg.r + 0.7152 * bg.g + 0.0722 * bg.b < 0.5)

        var generation = atlas.generation
        build(visible, document: viewport.document, overlay: overlay, scale: scale, width: Float(layer.bounds.width))
        if atlas.generation != generation {
            // The atlas filled mid-frame and started over: entries placed before that point are stale.
            generation = atlas.generation
            build(visible, document: viewport.document, overlay: overlay, scale: scale, width: Float(layer.bounds.width))
        }

        inFlight.wait()
        guard let drawable = layer.nextDrawable() else {
            inFlight.signal()
            return false
        }
        guard let buffer = instanceBuffer(count: instances.count) else {
            inFlight.signal()
            return false
        }
        if !instances.isEmpty {
            instances.withUnsafeBytes { raw in
                if let base = raw.baseAddress { buffer.contents().copyMemory(from: base, byteCount: raw.count) }
            }
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        let background = palette.background
        pass.colorAttachments[0].clearColor = MTLClearColor(red: Double(background.r), green: Double(background.g),
                                                            blue: Double(background.b), alpha: 1)
        guard let commands = queue.makeCommandBuffer(),
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else {
            inFlight.signal()
            return false
        }
        var uniforms = SIMD2<Float>(Float(drawable.texture.width), Float(drawable.texture.height))
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(buffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<SIMD2<Float>>.size, index: 1)
        encoder.setFragmentTexture(atlas.mono, index: 0)
        encoder.setFragmentTexture(atlas.color, index: 1)
        encoder.setFragmentTexture(emptyTexture, index: 2)
        if !instances.isEmpty {
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: instances.count)
        }
        for (quad, texture) in imageQuads {
            var quad = quad
            encoder.setVertexBytes(&quad, length: MemoryLayout<QuadInstance>.stride, index: 0)
            encoder.setFragmentTexture(texture, index: 2)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: 1)
        }
        encoder.endEncoding()
        let encoded = CACurrentMediaTime()
        let stats = stats
        let semaphore = inFlight
        let quadCount = instances.count
        #if targetEnvironment(simulator)
        // The simulator's drawables have no present callback: the GPU's end time stands in for the present time.
        let recordsPresent = active
        #endif
        commands.addCompletedHandler { buffer in
            let gpu = (buffer.gpuEndTime - buffer.gpuStartTime) * 1000
            stats.recordGPU(gpu)
            #if targetEnvironment(simulator)
            if recordsPresent { stats.recordPresented(buffer.gpuEndTime) }
            #endif
            semaphore.signal()
        }
        #if !targetEnvironment(simulator)
        if active {
            drawable.addPresentedHandler { drawable in
                stats.recordPresented(drawable.presentedTime)
            }
        }
        #endif
        commands.present(drawable)
        commands.commit()
        stats.recordFrame(started: started, cpuMs: (encoded - started) * 1000, layoutMs: (layoutDone - started) * 1000,
                          syncLayouts: syncLayouts, quads: quadCount, active: active)
        return true
    }

    /// The next of three instance buffers, grown to hold `count` quads (nil when the device has no memory left:
    /// the frame is skipped).
    private func instanceBuffer(count: Int) -> MTLBuffer? {
        let bytes = max(1, count) * MemoryLayout<QuadInstance>.stride
        if buffers.count < 3 {
            guard let buffer = device.makeBuffer(length: max(bytes, 256 * 1024), options: .storageModeShared) else {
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

    private func color(_ index: ColorIndex) -> SIMD4<Float> {
        let c = palette[index]
        return SIMD4(c.r, c.g, c.b, c.a)
    }

    func color(_ role: ColorRole) -> SIMD4<Float> { color(role.rawValue) }

    /// How far left a block's sideways content draws, in pixels, and its box: the left and right edges and each one's
    /// fade. On whole pixels, as a browser scrolls, so text keeps its shapes at every offset.
    private func scrolled(_ block: TranscriptViewport.VisibleBlock, scale: Float) -> (by: Float, clip: SIMD4<Float>) {
        guard let box = block.block.sideways, let look = block.sideways else { return (0, .zero) }
        return ((Float(look.offset) * scale).rounded(),
                SIMD4((Float(box.rect.minX) * scale).rounded(), (Float(box.rect.maxX) * scale).rounded(),
                      Float(look.left) * scale, Float(look.right) * scale))
    }

    func build(_ visible: [TranscriptViewport.VisibleBlock], document: TranscriptDocument, overlay: Overlay,
                       scale: Float, width: Float) {
        instances.removeAll(keepingCapacity: true)
        imageQuads.removeAll(keepingCapacity: true)
        // Rectangles under text.
        let shift = overlay.shift
        for (position, block) in visible.enumerated() {
            let top = Float(block.y) + shift
            // Blocks start on whole pixels (TranscriptViewport.frame), so a block's height and the step to the next
            // block's top can differ by a pixel's part. A slice that runs on into the next block (a card's middle,
            // square at its foot) meets that top exactly; it showed the page as a 1 px line through a code card
            // (verify 627660d 3-code-stray-line).
            let step = position + 1 < visible.count ? Float(visible[position + 1].y - block.y - Double(block.block.height)) : 0
            let slide = scrolled(block, scale: scale)
            for rect in block.block.rects {
                let joins = step != 0 && abs(step) <= 1 && rect.rect.maxY >= block.block.height - 0.001
                    && (rect.corners & 12 == 0 || rect.radius == 0)
                instances.append(QuadInstance(
                    origin: SIMD2(Float(rect.rect.minX) * scale - slide.by, (top + Float(rect.rect.minY)) * scale),
                    size: SIMD2(Float(rect.rect.width) * scale, (Float(rect.rect.height) + (joins ? step : 0)) * scale),
                    uv: .zero, color: color(rect.color), radius: rect.radius * scale, corners: UInt32(rect.corners),
                    kind: 2, stroke: rect.strokeWidth * scale, strokeColor: color(rect.strokeColor), clip: slide.clip))
            }
            if let active = overlay.control, active.block == block.index, active.index < block.block.controls.count {
                let control = block.block.controls[active.index]
                let fill = overlay.controlPressed ? control.pressed : control.hover
                if fill != TranscriptPalette.clear {
                    instances.append(QuadInstance(
                        origin: SIMD2(Float(control.rect.minX) * scale, (top + Float(control.rect.minY)) * scale),
                        size: SIMD2(Float(control.rect.width) * scale, Float(control.rect.height) * scale),
                        uv: .zero, color: color(fill), radius: control.radius * scale, corners: 15, kind: 2))
                }
            }
            let hovered = overlay.control?.block == block.index ? overlay.control?.index : nil
            for icon in block.block.icons {
                if !icon.isDrawn(item: Int(document.blocks[block.index].item), hovered: overlay.hoveredItem) { continue }
                let ink = block.block.hoverInk(at: CGPoint(x: icon.rect.midX, y: icon.rect.midY), hovered: hovered) ?? icon.color
                guard let entry = atlas.icon(named: icon.name, size: icon.rect.size) else { continue }
                instances.append(QuadInstance(
                    origin: SIMD2((Float(icon.rect.minX) * scale).rounded(), ((top + Float(icon.rect.minY)) * scale).rounded()),
                    size: SIMD2(Float(entry.width), Float(entry.height)),
                    uv: SIMD4(Float(entry.x), Float(entry.y), Float(entry.width), Float(entry.height)),
                    color: color(ink), radius: 0, corners: 0, kind: 4))
            }
            if let frame = block.block.imageFrame {
                let id = document.items[Int(document.blocks[block.index].item)].id
                if let texture = imageTextures[id] {
                    let laid = block.block
                    // On whole pixels, as a browser places an image: a fractional edge would lose a column
                    // (verifier on 215a408: the 34 pt chip drew 33 px wide).
                    let left = (Float(frame.minX) * scale).rounded(), right = (Float(frame.maxX) * scale).rounded()
                    let upper = ((top + Float(frame.minY)) * scale).rounded()
                    let lower = ((top + Float(frame.maxY)) * scale).rounded()
                    imageQuads.append((QuadInstance(
                        origin: SIMD2(left, upper),
                        size: SIMD2(right - left, lower - upper),
                        uv: laid.imageFills ? Self.coverCrop(texture: texture, frame: frame) : .zero,
                        color: SIMD4(1, 1, 1, 1), radius: Float(laid.imageRadius) * scale, corners: 15, kind: 3), texture))
                    // Its outline goes over it, on the same pixels (a browser paints an outline above the image).
                    if laid.imageOutline != TranscriptPalette.clear {
                        imageQuads.append((QuadInstance(
                            origin: SIMD2(left, upper), size: SIMD2(right - left, lower - upper), uv: .zero,
                            color: color(TranscriptPalette.clear), radius: Float(laid.imageRadius) * scale, corners: 15,
                            kind: 2, stroke: scale, strokeColor: color(laid.imageOutline)), emptyTexture))
                    }
                }
            }
        }
        // Selection.
        if let selection = overlay.selection, !selection.isEmpty {
            // Fit to what its two ends sit on, as the pane's adaptive `::selection` (a prompt bubble darkens it).
            let ends = [selection.lower.block, selection.upper.block].filter { document.blocks.indices.contains($0) }
                .map { (item: document.items[Int(document.blocks[$0].item)], block: document.blocks[$0].kind) }
            let selectionColor = color(document.presenter.selectionColor(ends: ends))
            for block in visible {
                // What the page makes unselectable (`user-select: none`: a "Worked for" label, a tool call's header
                // button, its "more" row, chrome) shows no highlight, as copy leaves it out (verifier on 71af9a2).
                let kind = document.blocks[block.index].kind
                if kind == .toolHeader || kind == .toolMore || document.isChrome(block: block.index) { continue }
                let length = (block.block.text as NSString).length
                guard let (lower, upper) = selection.range(in: block.index, length: length) else { continue }
                let slide = scrolled(block, scale: scale)
                for rect in block.block.selectionRects(lower, upper, contentWidth: CGFloat(width)) {
                    instances.append(QuadInstance(
                        origin: SIMD2(Float(rect.minX) * scale - slide.by, (Float(block.y) + shift + Float(rect.minY)) * scale),
                        size: SIMD2(Float(rect.width) * scale, Float(rect.height) * scale),
                        uv: .zero, color: selectionColor, radius: 0, corners: 0, kind: 2, // square, as a web page's
                        clip: slide.clip))
                }
            }
        }
        // Glyphs.
        var roleColors: [SIMD4<Float>] = (0..<256).map { color(ColorIndex($0)) }
        let steps = Float(GlyphAtlas.subpixelSteps)
        for block in visible {
            let top = Float(block.y) + shift
            let item = Int(document.blocks[block.index].item)
            let hovered = overlay.control?.block == block.index ? overlay.control?.index : nil
            // A cut line's last glyph draws up to the cut, on the whole pixel at or before it (LaidBlock.glyphClipRight).
            let clip = (Float(block.block.glyphClipRight) * scale).rounded(.down)
            let slide = scrolled(block, scale: scale), box = slide.clip
            for glyph in block.block.glyphs {
                if !glyph.isDrawn(item: item, hovered: overlay.hoveredItem) { continue }
                let ink = hovered == nil ? nil
                    : block.block.hoverInk(at: CGPoint(x: CGFloat(glyph.x) + 1, y: CGFloat(glyph.y) - 4), hovered: hovered)
                let penX = glyph.x * scale - slide.by
                // Scrolled out of its box: most of a wide table's glyphs, not looked up.
                if box.y > 0, penX > box.y || penX < box.x - 64 * scale { continue }
                let whole = penX.rounded(.down)
                let subpixel = min(GlyphAtlas.subpixelSteps - 1, Int(((penX - whole) * steps).rounded(.down)))
                guard let entry = atlas.entry(font: glyph.font, glyph: glyph.glyph, subpixel: subpixel) else { continue }
                let baseline = ((top + glyph.y) * scale).rounded()
                let left = whole + Float(entry.left)
                guard left < clip else { continue }
                let inked = min(Float(entry.width), clip - left)
                instances.append(QuadInstance(
                    origin: SIMD2(left, baseline - Float(entry.top)),
                    size: SIMD2(inked, Float(entry.height)),
                    uv: SIMD4(Float(entry.x), Float(entry.y), inked, Float(entry.height)),
                    color: entry.color ? SIMD4(1, 1, 1, 1) : roleColors[Int(ink ?? glyph.color)],
                    radius: 0, corners: 0, kind: entry.color ? 1 : 0, clip: box))
            }
            // The box's thumb, while it scrolls and a moment after, under the same fades (they mask the whole box).
            if let look = block.sideways, look.ink > 0 {
                var ink = color(.scrollIndicator)
                ink.w *= Float(look.ink)
                instances.append(QuadInstance(
                    origin: SIMD2(Float(look.thumb.minX) * scale, (top + Float(look.thumb.minY)) * scale),
                    size: SIMD2(Float(look.thumb.width) * scale, Float(look.thumb.height) * scale),
                    uv: .zero, color: ink, radius: Float(look.thumb.height) * scale / 2, corners: 15, kind: 2, clip: box))
            }
        }
        roleColors.removeAll()
        if let indicator = overlay.scrollIndicator {
            instances.append(QuadInstance(
                origin: SIMD2(Float(indicator.minX) * scale, Float(indicator.minY) * scale),
                size: SIMD2(Float(indicator.width) * scale, Float(indicator.height) * scale),
                uv: .zero, color: color(.scrollIndicator), radius: Float(indicator.width) * scale / 2, corners: 15,
                kind: 2))
        }
    }
}
