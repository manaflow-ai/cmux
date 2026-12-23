import CmuxMetalTranscriptCore
import CoreGraphics
import Metal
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

/// The boxes a run scrolls in, as the shader reads them (`TranscriptShaders.Band`): each one's top and bottom edge and
/// how far each edge fades, in pixels.
struct QuadBand: Equatable {
    static let open = SIMD4<Float>(-1e6, 1e6, 0, 0)
    var inner = QuadBand.open
    var outer = QuadBand.open
    /// The card whose foot the box is (``ScrollBoxRule/Card``), its corners round: left and right edge, radius, foot. Radius 0:
    /// none.
    var card = SIMD4<Float>.zero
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
    var instances: [QuadInstance] = []
    private(set) var imageQuads: [(QuadInstance, MTLTexture)] = []
    /// What is drawn over all that, pictures too (TranscriptRenderer+Notes.swift).
    var above: [QuadInstance] = []
    /// The frame's boxes: a quad's kind carries its place here from bit 8 on. The first is no box.
    private(set) var bands = [QuadBand()]
    private let emptyTexture: MTLTexture
    private var imageTextures: [String: MTLTexture] = [:]
    /// A reply's pictures, by their source.
    private(set) var pictures: [String: MTLTexture] = [:]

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
    /// Find's colours fit to what its matches stand on (TranscriptRenderer+Find.swift).
    var fits: [FindFit: (fill: SIMD4<Float>, ink: SIMD4<Float>)] = [:]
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
    }

    func configure(_ layer: CAMetalLayer) {
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        // Else a wide-gamut screen takes the numbers for its own, and every colour comes out stronger than a browser's.
        layer.colorspace = TranscriptPixels.space
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.maximumDrawableCount = 3
        #if os(macOS)
        layer.displaySyncEnabled = true
        #endif
    }

    /// Images by item id (the host's loader); a missing one draws as its placeholder.
    func setImage(_ image: TranscriptPixels?, for id: String) { imageTextures[id] = image?.texture(on: queue) }

    func setPicture(_ picture: TranscriptPixels, for src: String) { pictures[src] = picture.texture(on: queue) }

    func hasPicture(_ src: String) -> Bool { pictures[src] != nil }

    /// Frees the pictures that are not `near` the reader once all take more than 128 MB; their host loads them again.
    func trimPictures(keeping near: Set<String>) {
        guard pictures.values.reduce(0, { $0 + $1.allocatedSize }) > 128 << 20 else { return }
        pictures = pictures.filter { near.contains($0.key) }
    }

    /// Frees those pictures.
    func dropPictures(where goes: (String) -> Bool) { pictures = pictures.filter { !goes($0.key) } }

    struct Overlay {
        var selection: TranscriptSelection?
        /// The control under the pointer, and whether it is held down (its hover or pressed fill).
        var control: TranscriptControlRef?
        var controlPressed = false
        /// Whether a button of block `block` just did what it says; nil: none did.
        var isDone: ((_ button: PlacedControl, _ block: Int) -> Bool)?
        /// The link under the pointer, and the words that a card says more of.
        var link: TranscriptLinkRef?, words: TranscriptLinkRef?
        /// What of block `block` the pointer is on: its control before its link, as a press goes to it, and such words with either.
        func pointing(at block: Int) -> [PointerTarget] {
            var on: [PointerTarget] = []
            if let control, control.block == block { on.append(.control(control.index)) } else if let link, link.block == block { on.append(.link(link.index)) }
            if let words, words.block == block { on.append(.words(words.index)) }
            return on
        }
        /// The code card under the pointer (its lines' blocks): the text under its corner buttons goes.
        var hoveredCard: Range<Int>?
        /// The rows whose buttons and time show, and the cards whose corner buttons do, each by its blocks, and how much of them.
        var rows: [(blocks: Range<Int>, ink: Float)] = []
        var cards: [(blocks: Range<Int>, ink: Float)] = []
        /// The blocks with a button that swaps its words under the pointer, and how far that is.
        var swaps: [(blocks: Range<Int>, ink: Float)] = []

        static func ink(_ shown: [(blocks: Range<Int>, ink: Float)], _ block: Int) -> Float {
            shown.reduce(0) { $1.blocks.contains(block) ? max($0, $1.ink) : $0 }
        }
        var scrollIndicator: CGRect?
        /// Find's matches, while it is open.
        var finder: TranscriptFinder?
        /// The comments on its words, and the selection once the reader let go of it.
        var notes: NoteBoard?
        var tips: TipBoard?
        var rests: TranscriptSelection?
        /// The blocks whose bubble is lit, and how much of the text's colour lies over it.
        var lit: (blocks: Range<Int>, ink: Float)?
        /// Points to move every block down by (the phone's rubber band).
        var shift: Float = 0
    }

    /// Builds and presents one frame. Returns false when no drawable was available.
    @discardableResult
    func draw(layer: CAMetalLayer, viewport: TranscriptViewport, overlay: Overlay, active: Bool) -> Bool {
        let started = CACurrentMediaTime()
        viewport.scale = Double(layer.contentsScale) * viewport.zoom
        let (visible, syncLayouts) = viewport.frame()
        let layoutDone = CACurrentMediaTime()
        let scale = Float(viewport.scale), width = Float(layer.bounds.width) / Float(viewport.zoom)
        if CGFloat(scale) != atlas.scale { atlas.reset(scale: CGFloat(scale)) }
        let bg = palette.background
        atlas.setLightText(0.2126 * bg.r + 0.7152 * bg.g + 0.0722 * bg.b < 0.5)

        overlay.notes?.frame(visible, rests: overlay.rests, width: viewport.document.context.width, now: started)
        overlay.tips?.frame(visible, width: viewport.document.context.width, now: started)
        var generation = atlas.generation
        build(visible, document: viewport.document, overlay: overlay, scale: scale, width: width)
        if atlas.generation != generation {
            // The atlas filled mid-frame and started over: entries placed before that point are stale.
            generation = atlas.generation
            build(visible, document: viewport.document, overlay: overlay, scale: scale, width: width)
        }

        inFlight.wait()
        guard let drawable = layer.nextDrawable() else {
            inFlight.signal()
            return false
        }
        guard let commands = encode(into: drawable.texture) else {
            inFlight.signal()
            return false
        }
        let encoded = CACurrentMediaTime()
        let stats = stats
        let semaphore = inFlight
        let quadCount = instances.count + above.count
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

    /// Draws what was put together into `texture`; nil when the device has no memory left.
    func encode(into texture: MTLTexture) -> MTLCommandBuffer? {
        guard let buffer = instanceBuffer(count: instances.count + above.count) else { return nil }
        let under = instances.count * MemoryLayout<QuadInstance>.stride
        for (quads, at) in [(instances, 0), (above, under)] {
            quads.withUnsafeBytes { raw in
                if let base = raw.baseAddress { (buffer.contents() + at).copyMemory(from: base, byteCount: raw.count) }
            }
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        let background = palette.background
        pass.colorAttachments[0].clearColor = MTLClearColor(red: Double(background.r), green: Double(background.g),
                                                            blue: Double(background.b), alpha: 1)
        guard let commands = queue.makeCommandBuffer(),
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        var uniforms = SIMD2<Float>(Float(texture.width), Float(texture.height))
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(buffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<SIMD2<Float>>.size, index: 1)
        let bandBytes = bands.count * MemoryLayout<QuadBand>.stride
        if bandBytes <= 4096 {
            encoder.setVertexBytes(&bands, length: bandBytes, index: 2)
        } else {
            encoder.setVertexBuffer(device.makeBuffer(bytes: &bands, length: bandBytes, options: .storageModeShared), offset: 0, index: 2)
        }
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
        if !above.isEmpty {
            encoder.setVertexBuffer(buffer, offset: under, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: above.count)
        }
        encoder.endEncoding()
        return commands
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

    func color(_ index: ColorIndex) -> SIMD4<Float> {
        let c = palette[index]
        return SIMD4(c.r, c.g, c.b, c.a)
    }

    func color(_ role: ColorRole) -> SIMD4<Float> { color(role.rawValue) }

    /// The colour `number` of `block`'s equations (``LaidEquations/tints``), or of the row its page laid out, whose control `hovered`
    /// the pointer is on; nil: none of its own.
    private func tint(_ number: UInt8, in block: LaidBlock, hovered: Int? = nil) -> SIMD4<Float>? {
        if let face = block.face { return face.color(number, hovered: hovered, of: palette).map { SIMD4($0.r, $0.g, $0.b, $0.a) } }
        guard number > 0, number <= block.equations.tints.count else { return nil }
        let c = block.equations.tints[Int(number) - 1]
        return SIMD4(c.r, c.g, c.b, c.a)
    }

    /// The pixels an equation's line at `from`, `size` large, is drawn on (webviews metalRows/md/schema.ts `MetalMathInk.r`).
    static func rule(_ rule: PlacedRect.Rule, _ from: SIMD2<Float>, _ size: SIMD2<Float>) -> [(at: SIMD2<Float>, size: SIMD2<Float>)] {
        func side(_ from: Float, _ size: Float, long: Bool) -> (at: Float, length: Float) {
            let start = whole(from), end = whole(from + size), length = max(1, long ? end - start : (size + 1 / 256).rounded(.down))
            return (!long && rule == .ending ? end - length : start, length)
        }
        let across = side(from.x, size.x, long: size.x >= size.y), down = side(from.y, size.y, long: size.y >= size.x)
        guard rule == .dashed else { return [(SIMD2(across.at, down.at), SIMD2(across.length, down.length))] }
        // Chromium's dashes: three times as long as the line is thick (two, from 3 px), two of it apart (one), the gaps then as wide
        // as lets one end at the line's end.
        let flat = across.length >= down.length, length = flat ? across.length : down.length, thick = flat ? down.length : across.length
        let dash = thick * (thick >= 3 ? 2 : 3), room = thick * (thick >= 3 ? 1 : 2)
        let fewest = max(1, ((length + room) / (dash + room)).rounded(.down))
        let wide = fewest > 1 ? (length - fewest * dash) / (fewest - 1) : room, tight = (length - (fewest + 1) * dash) / fewest
        let gap = tight <= 0 || abs(wide - room) < abs(tight - room) ? wide : tight
        return stride(from: 0, to: length, by: max(1, dash + gap)).map { at in
            let run = min(dash, length - at)
            return flat ? (SIMD2(across.at + at, down.at), SIMD2(run, thick)) : (SIMD2(across.at, down.at + at), SIMD2(thick, run))
        }
    }

    /// How far left a block's sideways content draws, in pixels, and its box: the left and right edges and each one's
    /// fade (below 0: an even one). On whole pixels, as a browser scrolls, so text keeps its shapes at every offset.
    struct Slide {
        var by: Float = 0
        var clip: SIMD4<Float> = .zero
    }

    /// `veiled`: its card's corner buttons show, and its text fades out over the 8 points before them
    /// (`--cv-code-corner-veil-fade`).
    func scrolled(_ block: TranscriptViewport.VisibleBlock, scale: Float, veiled: Bool) -> Slide {
        guard let box = block.block.sideways, let look = block.sideways else { return Slide() }
        var right = Float(box.rect.maxX) * scale, fade = Float(look.right) * (look.evenly ? -scale : scale)
        if veiled, box.veil > 0 { right -= Float(box.veil) * scale; fade = -8 * scale }
        return Slide(by: (Float(look.offset) * scale).rounded(),
                     clip: SIMD4((Float(box.rect.minX) * scale).rounded(), right.rounded(), Float(look.left) * scale, fade))
    }

    /// A quad kind of `block`, held in the boxes the block scrolls in: `fades`, it fades at their edges with the text; else
    /// it is only cut there, but for a box whose fades mask everything in it.
    func held(_ kind: UInt32, in block: TranscriptViewport.VisibleBlock, fades: Bool, shift: Float, scale: Float) -> UInt32 {
        held(kind, in: block.bands[...], fades: fades, shift: shift, scale: scale)
    }

    private func held(_ kind: UInt32, in boxes: ArraySlice<PageHeights.Band>, fades: Bool, shift: Float, scale: Float) -> UInt32 {
        guard let inner = boxes.first else { return kind }
        func edges(_ band: PageHeights.Band) -> SIMD4<Float> {
            let faded: Float = fades || band.fadesAll ? scale : 0
            return SIMD4(Self.whole((Float(band.top - (fades ? band.over : 0)) + shift) * scale), Self.whole((Float(band.bottom) + shift) * scale),
                         Float(band.fadeTop) * faded, Float(band.fadeBottom) * faded)
        }
        var band = QuadBand(inner: edges(inner), outer: boxes.dropFirst().first.map(edges) ?? QuadBand.open)
        if let box = boxes.prefix(2).first(where: { $0.card != nil }), let card = box.card {
            let across = Self.pixels(Float(card.left) * scale, Float(card.right) * scale, snaps: true)
            band.card = SIMD4(across.at, across.at + across.length, Float(card.radius) * scale, Self.whole((Float(box.bottom) + shift) * scale))
        }
        // A box's blocks come one after another, each with quads that fade and quads that do not.
        for index in stride(from: bands.count - 1, through: max(1, bands.count - 4), by: -1) where bands[index] == band {
            return kind | UInt32(index) << 8
        }
        bands.append(band)
        return kind | UInt32(bands.count - 1) << 8
    }

    /// The glyphs of `block` in the runs they draw in, each with how it scrolls: all of them; or, of a line that scrolls
    /// with its card's others, the part that shows (one line can run for megabytes) and what stays put beside it.
    private func runs(of block: LaidBlock, _ slide: Slide, scale: Float) -> [(Range<Int>, Slide)] {
        let count = block.glyphs.count
        guard let line = block.sideways?.shared else { return [(0..<count, slide)] }
        guard !line.isEmpty else { return [(0..<count, Slide())] }
        var shown = line
        if slide.clip.y > 0 {
            // A glyph draws a little past its pen: 64 points covers the widest.
            let from = (slide.clip.x + slide.by) / scale - 64, to = (slide.clip.y + slide.by) / scale
            shown = Self.first(in: block.glyphs, line) { $0.x >= from }..<Self.first(in: block.glyphs, line) { $0.x > to }
        }
        return [(shown, slide), (0..<line.lowerBound, Slide()), (line.upperBound..<count, Slide())]
    }

    /// The first of `glyphs` in `range` that is `past`, which every one after it is too.
    private static func first(in glyphs: [PlacedGlyph], _ range: Range<Int>, past: (PlacedGlyph) -> Bool) -> Int {
        var low = range.lowerBound, high = range.upperBound
        while low < high {
            let middle = (low + high) / 2
            if past(glyphs[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }

    /// The nearest whole pixel, a half up on both sides of the view's top, as a browser rounds. A sum of heights can come out a
    /// hair under its half: that counts as one, so the line and the edge that meet there still do.
    static func whole(_ at: Float) -> Float { (at + 0.5 + 1 / 256).rounded(.down) }

    /// The pixels a rectangle runs over from `from` to `to`: where edges snap, from the nearest whole one to the nearest, and
    /// never none (Chromium's `ToPixelSnappedRect`).
    static func pixels(_ from: Float, _ to: Float, snaps: Bool) -> (at: Float, length: Float) {
        guard snaps, to > from else { return (from, to - from) }
        let at = whole(from)
        return (at, max(1, whole(to) - at))
    }

    /// What lies over `picture` of `block`, whose top is at `top`, with the pointer on its control `hovered`: drawn with the pictures, which are
    /// over everything else.
    private func quads(over picture: PlacedPicture, of block: LaidBlock, hovered: Int?, top: Float, held: UInt32, scale: Float, snaps: Bool) -> [QuadInstance] {
        picture.over.flatMap { part -> [QuadInstance] in
            switch part {
            case .rect(let rect):
                let across = Self.pixels(Float(rect.rect.minX) * scale, Float(rect.rect.maxX) * scale, snaps: snaps)
                let down = Self.pixels((top + Float(rect.rect.minY)) * scale, (top + Float(rect.rect.maxY)) * scale, snaps: snaps)
                let own = tint(rect.tint, in: block, hovered: hovered), isLine = rect.strokeWidth > 0
                return [QuadInstance(origin: SIMD2(across.at, down.at), size: SIMD2(across.length, down.length), uv: .zero,
                                     color: isLine ? color(rect.color) : own ?? color(rect.color), radius: rect.radius * scale, corners: UInt32(rect.corners),
                                     kind: 2 | held, stroke: isLine ? max(1, rect.strokeWidth * scale) : 0,
                                     strokeColor: isLine ? own ?? color(rect.strokeColor) : color(rect.strokeColor))]
            case .icon(let icon):
                guard let entry = atlas.icon(named: icon.name, size: icon.rect.size, outline: icon.outline) else { return [] }
                return [QuadInstance(origin: SIMD2(Self.whole(Float(icon.rect.minX) * scale), Self.whole((top + Float(icon.rect.minY)) * scale)),
                                     size: SIMD2(Float(entry.width), Float(entry.height)),
                                     uv: SIMD4(Float(entry.x), Float(entry.y), Float(entry.width), Float(entry.height)),
                                     color: tint(icon.tint, in: block, hovered: hovered) ?? color(icon.color), radius: 0,
                                     corners: 0, kind: 4 | held)]
            case .glyphs(let glyphs):
                return glyphs.compactMap { glyph in
                    let pen = glyph.x * scale, at = pen.rounded(.down)
                    let step = min(GlyphAtlas.subpixelSteps - 1, Int(((pen - at) * Float(GlyphAtlas.subpixelSteps)).rounded(.down)))
                    guard let entry = atlas.entry(font: glyph.font, glyph: glyph.glyph, subpixel: step) else { return nil }
                    return QuadInstance(origin: SIMD2(at + Float(entry.left), Self.whole((top + glyph.y) * scale) - Float(entry.top)),
                                        size: SIMD2(Float(entry.width), Float(entry.height)),
                                        uv: SIMD4(Float(entry.x), Float(entry.y), Float(entry.width), Float(entry.height)),
                                        color: tint(glyph.tint, in: block, hovered: hovered) ?? color(glyph.color),
                                        radius: 0, corners: 0, kind: held)
                }
            }
        }
    }

    func build(_ visible: [TranscriptViewport.VisibleBlock], document: TranscriptDocument, overlay: Overlay,
                       scale: Float, width: Float) {
        instances.removeAll(keepingCapacity: true)
        imageQuads.removeAll(keepingCapacity: true)
        above.removeAll(keepingCapacity: true)
        bands.removeSubrange(1...)
        // Rectangles under text.
        let shift = overlay.shift, snaps = document.presenter.snapsEdges
        for (position, block) in visible.enumerated() {
            let top = Float(block.y) + shift
            // Blocks that start on whole pixels (TranscriptViewport.frame): a block's height and the step to the next
            // block's top can differ by a pixel's part. A slice that runs on into the next block (a card's middle,
            // square at its foot) meets that top exactly; it showed the page as a 1 px line through a code card
            // (verify 627660d 3-code-stray-line).
            // Under a block held at its box's top the lines start at its foot, wherever theirs are.
            let step = position + 1 < visible.count && visible[position + 1].index > block.index && visible[position + 1].bands.first?.underPin != true
                ? Float(visible[position + 1].y - block.y - Double(block.block.height)) : 0
            let cut = held(0, in: block, fades: false, shift: shift, scale: scale)
            let faded = held(0, in: block, fades: true, shift: shift, scale: scale)
            // The card a line scrolls in stays: only a box of the block's own moves its rectangles.
            let box = scrolled(block, scale: scale, veiled: false)
            let slide = block.block.sideways?.shared == nil ? box : Slide()
            let mask = SIMD4(0, box.clip.y, 0, box.clip.w)
            let pointing = overlay.pointing(at: block.index)
            // A card cut short by its box ends at the box's foot, not where its last line would close it.
            let cutShort = block.bands.contains { $0.card != nil }
            let hovered = overlay.control?.block == block.index ? overlay.control?.index : nil
            for rect in block.block.rects where rect.isDrawn(pointing: pointing) {
                if let rule = rect.rule {
                    let kind = 2 | (rect.fades ? faded : cut), ink = tint(rect.tint, in: block.block) ?? color(rect.color)
                    let from = SIMD2<Float>(Float(rect.rect.minX) * scale - box.by, (top + Float(rect.rect.minY)) * scale)
                    let size = SIMD2<Float>(Float(rect.rect.width) * scale, Float(rect.rect.height) * scale)
                    for line in Self.rule(rule, from, size) {
                        instances.append(QuadInstance(origin: line.at, size: line.size, uv: .zero, color: ink, radius: 0, corners: 0, kind: kind, clip: box.clip))
                    }
                    continue
                }
                let own = block.block.face == nil ? nil : tint(rect.tint, in: block.block, hovered: hovered), isLine = rect.strokeWidth > 0
                if own?.w == 0 { continue }
                let joins = step != 0 && abs(step) <= 1 && block.block.face == nil && rect.rect.maxY >= block.block.height - 0.001
                    && (rect.corners & 12 == 0 || rect.radius == 0)
                let across = Self.pixels(Float(rect.rect.minX) * scale - slide.by, Float(rect.rect.maxX) * scale - slide.by, snaps: snaps)
                let down = Self.pixels((top + Float(rect.rect.minY)) * scale, (top + Float(rect.rect.maxY) + (joins ? step : 0)) * scale, snaps: snaps)
                instances.append(QuadInstance(
                    origin: SIMD2(across.at, down.at), size: SIMD2(across.length, down.length),
                    uv: .zero, color: isLine ? color(rect.color) : own ?? color(rect.color), radius: rect.radius * scale,
                    corners: cutShort && rect.corners == 12 ? 0 : UInt32(rect.corners), kind: 2 | (rect.fades ? faded : cut),
                    stroke: isLine ? max(1, rect.strokeWidth * scale) : 0, strokeColor: isLine ? own ?? color(rect.strokeColor) : color(rect.strokeColor),
                    clip: rect.fades ? mask : slide.clip))
                if let lit = overlay.lit, rect.color == MacColor.bubble.index, lit.blocks.contains(block.index), var wash = instances.last {
                    wash.color = color(MacColor.text.index)
                    wash.color.w = lit.ink
                    instances.append(wash)
                }
            }
            // Its ring there, around the corners.
            for foot in block.feet {
                let card = foot.card, radius = Float(card.radius) * scale, bottom = Self.whole((Float(foot.bottom) + shift) * scale)
                let across = Self.pixels(Float(card.left) * scale, Float(card.right) * scale, snaps: true)
                let rows = PageHeights.Band(top: foot.bottom - card.radius * 0.8, bottom: foot.bottom, fadeBottom: foot.fade, fadesAll: foot.fade > 0)
                instances.append(QuadInstance(
                    origin: SIMD2(across.at, bottom - 3 * radius), size: SIMD2(across.length, 3 * radius), uv: .zero, color: .zero, radius: radius,
                    corners: 12, kind: held(2, in: ([rows] + foot.bands)[...], fades: false, shift: shift, scale: scale), stroke: scale,
                    strokeColor: color(card.ring)))
            }
        }
        // What lies over the rectangles, its own block's and any its block hangs over.
        for block in visible {
            let top = Float(block.y) + shift
            let cut = held(0, in: block, fades: false, shift: shift, scale: scale)
            let faded = held(0, in: block, fades: true, shift: shift, scale: scale)
            let card = Overlay.ink(overlay.cards, block.index), row = Overlay.ink(overlay.rows, block.index)
            if let active = overlay.control, active.block == block.index, active.index < block.block.controls.count {
                let control = block.block.controls[active.index]
                let fill = overlay.controlPressed ? control.pressed : control.hover
                if fill != TranscriptPalette.clear {
                    for rect in control.filled {
                        let across = Self.pixels(Float(rect.minX) * scale, Float(rect.maxX) * scale, snaps: snaps)
                        let down = Self.pixels((top + Float(rect.minY)) * scale, (top + Float(rect.maxY)) * scale, snaps: snaps)
                        var ink = color(fill)
                        if control.isOff { ink.w *= 0.5 }
                        instances.append(QuadInstance(
                            origin: SIMD2(across.at, down.at), size: SIMD2(across.length, down.length), uv: .zero,
                            color: ink, radius: control.radius * scale, corners: 15, kind: 2 | cut))
                    }
                }
            }
            let hovered = overlay.control?.block == block.index ? overlay.control?.index : nil
            let done = overlay.isDone.map { isDone in block.block.controls.filter { isDone($0, block.index) } } ?? []
            for var icon in block.block.icons {
                var shows = icon.ink(card: card, row: row)
                // A button that did it: a check for its mark, in full where its own is faint.
                if let button = done.first(where: { $0.contains(CGPoint(x: icon.rect.midX, y: icon.rect.midY)) }), let mark = document.presenter.doneIcon {
                    icon.name = mark
                    if button.doneInk != TranscriptPalette.clear { (icon.color, shows) = (button.doneInk, 1) }
                }
                guard shows > 0 else { continue }
                let ink = block.block.hoverInk(at: CGPoint(x: icon.rect.midX, y: icon.rect.midY), hovered: hovered) ?? icon.color
                guard let entry = atlas.icon(named: icon.name, size: icon.rect.size, outline: icon.outline) else { continue }
                // An equation's part goes with its words.
                let slide = icon.outline == nil ? Slide() : scrolled(block, scale: scale, veiled: false)
                var paint = tint(icon.tint, in: block.block, hovered: hovered) ?? color(ink)
                paint.w *= shows
                if paint.w <= 0 { continue }
                instances.append(QuadInstance(
                    origin: SIMD2(Self.whole(Float(icon.rect.minX) * scale - slide.by), Self.whole((top + Float(icon.rect.minY)) * scale)),
                    size: SIMD2(Float(entry.width), Float(entry.height)),
                    uv: SIMD4(Float(entry.x), Float(entry.y), Float(entry.width), Float(entry.height)),
                    color: paint, radius: 0, corners: 0, kind: 4 | (icon.outline == nil ? cut : faded), clip: slide.clip))
            }
            /// On whole pixels, as a browser places an image: a fractional edge would lose a column (verifier on 215a408: the 34 pt
            /// chip drew 33 px wide). Its outline goes over it, on the same pixels (a browser paints an outline above the image).
            func place(_ texture: MTLTexture, in frame: CGRect, fills: Bool, radius: CGFloat, outline: ColorIndex) {
                let left = Self.whole(Float(frame.minX) * scale), right = Self.whole(Float(frame.maxX) * scale)
                let upper = Self.whole((top + Float(frame.minY)) * scale), lower = Self.whole((top + Float(frame.maxY)) * scale)
                imageQuads.append((QuadInstance(
                    origin: SIMD2(left, upper), size: SIMD2(right - left, lower - upper),
                    uv: fills ? Self.coverCrop(texture: texture, frame: frame) : .zero,
                    color: SIMD4(1, 1, 1, 1), radius: Float(radius) * scale, corners: 15, kind: 3 | faded), texture))
                guard outline != TranscriptPalette.clear else { return }
                imageQuads.append((QuadInstance(
                    origin: SIMD2(left, upper), size: SIMD2(right - left, lower - upper), uv: .zero,
                    color: color(TranscriptPalette.clear), radius: Float(radius) * scale, corners: 15,
                    kind: 2 | faded, stroke: scale, strokeColor: color(outline)), emptyTexture))
            }
            let laid = block.block
            if let frame = laid.imageFrame, let texture = imageTextures[document.items[Int(document.blocks[block.index].item)].id] {
                place(texture, in: frame, fills: laid.imageFills, radius: laid.imageRadius, outline: laid.imageOutline)
            }
            for picture in laid.pictures where picture.sized {
                if let texture = pictures[picture.src] {
                    place(texture, in: picture.frame, fills: picture.fills, radius: picture.radius, outline: picture.outline)
                }
                for quad in quads(over: picture, of: laid, hovered: hovered, top: top, held: faded, scale: scale, snaps: snaps) { imageQuads.append((quad, emptyTexture)) }
            }
        }
        if let notes = overlay.notes { draw(notes, visible, overlay: overlay, scale: scale, snaps: snaps) }
        if let tip = overlay.tips?.shown { put(tip.card, at: tip.frame.origin, shift: overlay.shift, scale: scale) }
        // Find's matches, under a selection.
        let current = overlay.finder.flatMap { mark(visible, $0, overlay: overlay, scale: scale, snaps: snaps) }
        // Selection.
        if let selection = overlay.selection, !selection.isEmpty {
            // Fit to what its two ends sit on, as the pane's adaptive `::selection` (a prompt bubble darkens it).
            let ends = [selection.lower.block, selection.upper.block].filter { document.blocks.indices.contains($0) }
                .map { (item: document.items[Int(document.blocks[$0].item)], block: document.blocks[$0].kind) }
            let selectionColor = color(document.presenter.selectionColor(ends: ends))
            for block in visible {
                // What the page makes unselectable shows no highlight, as copy leaves it out (verifier on 71af9a2).
                if document.isButton(block: block.index) { continue }
                let length = (block.block.text as NSString).length
                guard let (lower, upper) = selection.range(in: block.index, length: length) else { continue }
                let slide = block.block.sideways?.shared?.isEmpty == true ? Slide()
                    : scrolled(block, scale: scale, veiled: overlay.hoveredCard?.contains(block.index) == true)
                let fill = held(2, in: block, fades: true, shift: shift, scale: scale)
                let top = Float(block.y) + shift
                for rect in block.block.selectionRects(lower, upper, contentWidth: CGFloat(width)) {
                    let across = Self.pixels(Float(rect.minX) * scale - slide.by, Float(rect.maxX) * scale - slide.by, snaps: snaps)
                    let down = Self.pixels((top + Float(rect.minY)) * scale, (top + Float(rect.maxY)) * scale, snaps: snaps)
                    instances.append(QuadInstance(
                        origin: SIMD2(across.at, down.at), size: SIMD2(across.length, down.length),
                        uv: .zero, color: selectionColor, radius: 0, corners: 0, kind: fill, // square, as a web page's
                        clip: slide.clip))
                }
            }
        }
        // Glyphs.
        var roleColors: [SIMD4<Float>] = (0..<256).map { color(ColorIndex($0)) }
        let steps = Float(GlyphAtlas.subpixelSteps)
        for block in visible {
            let top = Float(block.y) + shift, row = Overlay.ink(overlay.rows, block.index), swapped = Overlay.ink(overlay.swaps, block.index)
            let hovered = overlay.control?.block == block.index ? overlay.control?.index : nil
            let scrolls = scrolled(block, scale: scale, veiled: overlay.hoveredCard?.contains(block.index) == true)
            let glyphs = block.block.glyphs, faded = held(0, in: block, fades: true, shift: shift, scale: scale)
            let match = current.flatMap { $0.block == block.index ? $0 : nil }
            for (run, slide) in runs(of: block.block, scrolls, scale: scale) {
                let box = slide.clip
                for index in run {
                    let glyph = glyphs[index]
                    let swap = glyph.swap, shows = glyph.revealsOnHover ? row : swap == .none ? 1 : swap == .comes ? swapped : 1 - swapped
                    if shows <= 0 { continue }
                    let ink = hovered == nil ? nil
                        : block.block.hoverInk(at: CGPoint(x: CGFloat(glyph.x) + 1, y: CGFloat(glyph.y) - 4), hovered: hovered)
                    let penX = glyph.x * scale - slide.by
                    // Scrolled out of its box: most of a wide table's glyphs, not looked up.
                    if box.y > 0, penX > box.y || penX < box.x - 64 * scale { continue }
                    let whole = penX.rounded(.down)
                    let subpixel = min(GlyphAtlas.subpixelSteps - 1, Int(((penX - whole) * steps).rounded(.down)))
                    guard let entry = atlas.entry(font: glyph.font, glyph: glyph.glyph, subpixel: subpixel) else { continue }
                    let baseline = Self.whole((top + glyph.y) * scale)
                    let own = match?.holds(glyph) == true ? match?.ink : tint(glyph.tint, in: block.block, hovered: hovered)
                    if own?.w == 0 { continue }
                    var paint = entry.color ? SIMD4(1, 1, 1, 1) : own ?? roleColors[Int(ink ?? glyph.color)]
                    paint.w *= shows
                    instances.append(QuadInstance(
                        origin: SIMD2(whole + Float(entry.left), baseline - Float(entry.top)),
                        size: SIMD2(Float(entry.width), Float(entry.height)),
                        uv: SIMD4(Float(entry.x), Float(entry.y), Float(entry.width), Float(entry.height)),
                        color: paint,
                        radius: 0, corners: 0, kind: (entry.color ? 1 : 0) | faded, clip: box))
                }
            }
            // The box's thumb, while it scrolls and a moment after, under the same fades (they mask the whole box).
            if let look = block.sideways, look.ink > 0 {
                var box = scrolled(block, scale: scale, veiled: false).clip
                box.x -= Float(block.block.sideways?.gutter ?? 0) * scale
                var ink = color(block.block.sideways?.thumb?.color ?? ColorRole.scrollIndicator.rawValue)
                ink.w *= Float(look.ink)
                let down = Self.pixels((top + Float(look.thumb.minY)) * scale, (top + Float(look.thumb.maxY)) * scale, snaps: snaps)
                instances.append(QuadInstance(
                    origin: SIMD2(Float(look.thumb.minX) * scale, down.at), size: SIMD2(Float(look.thumb.width) * scale, down.length),
                    uv: .zero, color: ink, radius: Float(look.thumb.height) * scale / 2, corners: 15,
                    kind: held(2, in: block, fades: false, shift: shift, scale: scale), clip: box))
            }
            // The thumbs of the boxes that end here on screen: the boxes' own fades mask them, as they do the page's.
            for thumb in block.thumbs {
                var ink = color(thumb.color)
                ink.w *= Float(thumb.ink)
                let down = Self.pixels((Float(thumb.rect.minY) + shift) * scale, (Float(thumb.rect.maxY) + shift) * scale, snaps: snaps)
                instances.append(QuadInstance(
                    origin: SIMD2(Float(thumb.rect.minX) * scale, down.at), size: SIMD2(Float(thumb.rect.width) * scale, down.length),
                    uv: .zero, color: ink, radius: Float(thumb.rect.width) * scale / 2, corners: 15,
                    kind: held(2, in: thumb.bands[...], fades: true, shift: shift, scale: scale)))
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
