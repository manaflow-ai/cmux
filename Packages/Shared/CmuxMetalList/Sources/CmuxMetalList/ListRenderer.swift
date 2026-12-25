// Source: CmuxMetalTranscript/Sources/CmuxMetalTranscript/TranscriptRenderer.swift (feat-cmux-next-metal-transcript):
// the same triple-buffered instanced draw and present path; here building quads from a ListFrame (row and
// primitive motion, clips and fades) with one draw call for the whole list. Dedupe into one shared package later.
import CmuxMetalListCore
import CoreGraphics
import IOSurface
import Metal
import QuartzCore
import simd

/// What a frame is drawn with besides its rows: the surface's settings when the main thread made the frame, so a
/// renderer drawing on its own queue never reads them from the main thread's objects.
struct ListRenderSettings: Equatable {
    /// The clear colour; nil clears to transparent (a list over a translucent sidebar material).
    var background: ListColor?
    /// Draws row bounds and marks rows laid out on the main thread this frame (`CMUX_METAL_LIST_DEBUG=1`).
    var debugOverlay = false
    /// The Mac's font smoothing (the atlas rasterizes again when it changes).
    var fontSmoothing: Bool
}

/// One frame to draw, made on the main thread. Everything in it is a value or immutable (`ListRowDisplay` is a
/// final class of `let`s, shared with the layout cache), so the main thread can go on to the next frame while a
/// render queue draws this one.
struct ListRenderJob {
    var frame: ListFrame
    var scale: CGFloat
    var settings: ListRenderSettings
    /// Where the frame's host images and symbols come from (`ListPictures`).
    var pictures: ListPictures = .live
    /// When the frame's work started (its display-link tick), and whether it is part of motion a bench measures.
    var started: CFTimeInterval = 0
    var active = false
    /// Whether the renderer records the frame's main-thread statistics. Off the main thread the surface records its
    /// own part (the frame made, handed over), which is what a bench compares.
    var recordsFrame = true
    /// Presented inside the main thread's Core Animation transaction (`ListSurface.presentsWithTransaction`): the frame
    /// shows in the same screen update as the views that transaction moves.
    var inTransaction = false
    /// When the main thread finished laying the frame out (`ListFrameSteps.layout`); 0: at `started`.
    var laidOut: CFTimeInterval = 0
    /// The surface's serial of the frame (`ListSurface.frameSerial`), logged when it is presented (`ListPresentLog`).
    var serial = 0
}

/// Where a frame's host pictures come from.
enum ListPictures {
    /// The frame is built on the main thread: ask the atlas's host side as each picture is drawn.
    case live
    /// The frame is built on the render queue: what the main thread resolved for it (`ListSurface.pictures(for:)`).
    case resolved(ListFramePictures)
}

/// The host images and symbols one frame draws, resolved on the main thread.
struct ListFramePictures {
    var images: [String: ListHostImage] = [:]
    var symbols: [ListSymbol: CGImage] = [:]
}

/// Draws a `ListFrame` into a CAMetalLayer (or an offscreen texture): every highlight, rectangle, glyph, symbol,
/// image, shadow and spinner of the visible rows in one instanced draw. A frame's CPU work is placing each
/// visible primitive and an atlas lookup per glyph run (`ListRenderer+Glyphs`); layout happened before (and is cached
/// per row).
///
/// Its state (the atlas's drawing side, the buffers, the quads, the glyph runs) belongs to one thread at a time: the
/// main thread, or the surface's render queue (`ListRenderQueue`) when it draws off the main thread. `stats` and
/// `drawables` are locked and read from any thread.
final class ListRenderer {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    let atlas: ListGlyphAtlas
    private var buffers: [MTLBuffer] = []
    private var bufferIndex = 0
    private let inFlight = DispatchSemaphore(value: 3)
    var quads: [ListQuad] = []
    /// The clear colour of the frame being drawn (`ListRenderSettings`).
    private(set) var background: ListColor?
    let stats = ListFrameStats()
    /// What reached the screen, for a bench (`ListSurface.presents`).
    let presents = ListPresentLog()
    /// The drawables handed out and not on screen yet: a frame waits a tick when every one is in use (`ListSurface`).
    let drawables = ListDrawableGate()
    /// Row bounds over the frame being drawn (`ListRenderSettings`).
    var debugOverlay = false
    /// The frame's Reduce Motion: dots hold still and breathe, shimmers do not draw.
    var reducedMotion = false
    /// The pictures of the frame being built.
    var pictures: ListPictures = .live
    /// Glyph runs placed this frame and the one before, and the atlas generation they were placed in
    /// (`ListRenderer+Glyphs`).
    var glyphRuns: [ListGlyphRunKey: ListGlyphRun] = [:]
    var previousGlyphRuns: [ListGlyphRunKey: ListGlyphRun] = [:]
    var glyphRunsGeneration = -1
    /// Glyph runs found placed already, and placed anew (tests read them).
    var glyphRunHits = 0, glyphRunMisses = 0
    /// A quad of this frame has a continuous corner: the corner field is bound (made the first time).
    var drawsContinuousCorners = false
    private var cornerField: MTLTexture?
    private let noCornerField: MTLTexture

    /// Keeps a frame's quads when only time moved in it (`ListRenderer+Build`'s still frames): on for iOS, where it
    /// came from (msb-ios-metal); off on the Mac, which builds every frame whole in its items' order.
    var keepsStillQuads = ListRenderer.keepsStillQuadsByDefault
    #if os(iOS)
    static let keepsStillQuadsByDefault = true
    #else
    static let keepsStillQuadsByDefault = false
    #endif
    /// The last still frame's key, its quads before its time-driven items, whether they drew a continuous corner, and
    /// its time-driven items (`ListRenderer+Build`).
    var still: Still?
    var stillQuads: [ListQuad] = []
    var stillDrawsContinuousCorners = false
    var timed: [Timed] = []
    /// Frames whose static quads were kept (tests).
    var framesKeptStill = 0

    init?(fonts: ListFontRegistry, scale: CGFloat, pipelines: ListPipelineCache,
          device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        guard let device, let queue = device.makeCommandQueue(),
              let placeholder = ListContinuousCorner.placeholder(device) else { return nil }
        self.device = device
        self.queue = queue
        noCornerField = placeholder
        guard let pipeline = try? pipelines.state(for: device) else { return nil }
        self.pipeline = pipeline
        guard let atlas = ListGlyphAtlas(device: device, fonts: fonts, scale: scale) else { return nil }
        self.atlas = atlas
    }

    /// Main thread, before any frame.
    func configure(_ layer: CAMetalLayer, background: ListColor?) {
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = background.map { $0.a >= 1 } ?? false
        layer.maximumDrawableCount = 3
        // Presented by the command buffer unless the surface presents with the transaction
        // (`ListSurface.presentsWithTransaction`, set per frame on the main thread).
        layer.presentsWithTransaction = false
        #if os(macOS)
        layer.displaySyncEnabled = true
        #endif
    }

    /// Takes a frame's settings: the atlas rasterizes again when the font smoothing changed.
    func apply(_ settings: ListRenderSettings) {
        background = settings.background
        debugOverlay = settings.debugOverlay
        if settings.fontSmoothing != atlas.fontSmoothing {
            atlas.fontSmoothing = settings.fontSmoothing
            atlas.reset()
        }
    }

    // MARK: Frames

    /// The drawables' surfaces this renderer has drawn into, while a probe watches (`ListRenderTracing.onEvent`).
    private var tracedDrawables: Set<UInt32> = []

    /// Builds and presents one frame. Returns false when no drawable was available (the frame is skipped).
    @discardableResult
    func draw(_ job: ListRenderJob, layer: CAMetalLayer) -> Bool {
        let trace = ListRenderTracing.onFrame
        let rasterizedBefore = atlas.rasterized
        apply(job.settings)
        if job.scale != atlas.scale { atlas.reset(scale: job.scale) }
        build(job.frame, scale: Float(job.scale), pictures: job.pictures)
        let built = CACurrentMediaTime()
        inFlight.wait()
        let asked = CACurrentMediaTime()
        let next = layer.nextDrawable()
        let drew = CACurrentMediaTime()
        drawables.waited((drew - asked) * 1000)
        guard let drawable = next, let commands = queue.makeCommandBuffer() else {
            inFlight.signal()
            return false
        }
        if ListRenderTracing.onEvent != nil {
            let id = drawable.texture.iosurface.map { IOSurfaceGetID($0) } ?? 0
            if id != 0, !tracedDrawables.contains(id) {
                tracedDrawables.insert(id)
                let texture = drawable.texture
                let count = tracedDrawables.count
                ListRenderTracing.event("drawable-new count=\(count) size=\(texture.width)x\(texture.height)")
            }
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
        let active = job.active
        let presents = presents
        let serial = job.serial
        #if targetEnvironment(simulator)
        let recordsPresent = active
        #endif
        let times = trace.map { _ in ListRenderTraceTimes() }
        if let trace, let times {
            let started = job.started, inTransaction = job.inTransaction, waited = (drew - asked) * 1000
            let inFlightWait = (asked - built) * 1000
            let rasterized = atlas.rasterized - rasterizedBefore, generation = atlas.generation
            commands.addScheduledHandler { _ in times.scheduled = CACurrentMediaTime() }
            commands.addCompletedHandler { buffer in
                trace(ListRenderTrace(serial: serial, started: started, encoded: encoded, scheduled: times.scheduled,
                                      presentCalled: times.presentCalled, gpuStart: buffer.gpuStartTime,
                                      gpuEnd: buffer.gpuEndTime, completed: CACurrentMediaTime(),
                                      inFlightWaitMs: inFlightWait, drawableWaitMs: waited,
                                      inTransaction: inTransaction, rasterized: rasterized, atlasGeneration: generation))
            }
        }
        commands.addCompletedHandler { buffer in
            stats.recordGPU((buffer.gpuEndTime - buffer.gpuStartTime) * 1000)
            presents.gpu(ms: (buffer.gpuEndTime - buffer.gpuStartTime) * 1000)
            #if targetEnvironment(simulator)
            // The simulator's drawables have no present callback: the GPU's end time stands in.
            if recordsPresent { stats.recordPresented(buffer.gpuEndTime) }
            presents.presented(serial: serial, presentedTime: 0, now: CACurrentMediaTime())
            drawables.shown()
            #endif
            semaphore.signal()
        }
        #if !targetEnvironment(simulator)
        drawable.addPresentedHandler { shown in
            if active { stats.recordPresented(shown.presentedTime) }
            presents.presented(serial: serial, presentedTime: shown.presentedTime, now: CACurrentMediaTime())
            drawables.shown()
        }
        #endif
        if job.inTransaction {
            // The present joins the current transaction: commit, wait until the GPU work is scheduled, then present on
            // this (main) thread, as `presentsWithTransaction` asks.
            commands.commit()
            commands.waitUntilScheduled()
            drawable.present()
        } else {
            commands.present(drawable)
            commands.commit()
        }
        times?.presentCalled = CACurrentMediaTime()
        if job.recordsFrame {
            // Where the frame's time went, from its start to its encode (`ListFrameSteps`).
            let laidOut = job.laidOut > 0 ? job.laidOut : job.started
            let steps = ListFrameSteps(layout: (laidOut - job.started) * 1000, build: (built - laidOut) * 1000,
                                       gpuWait: (asked - built) * 1000, drawableWait: (drew - asked) * 1000,
                                       encode: (encoded - drew) * 1000)
            stats.recordFrame(started: job.started, cpuMs: (encoded - job.started) * 1000, frame: job.frame,
                              quads: quadCount, steps: steps)
        }
        return true
    }

    /// Renders a frame into a new texture and waits for the GPU (tests, context-menu previews).
    func renderOffscreen(_ job: ListRenderJob, pixelWidth: Int, pixelHeight: Int) -> MTLTexture? {
        apply(job.settings)
        if job.scale != atlas.scale { atlas.reset(scale: job.scale) }
        build(job.frame, scale: Float(job.scale), pictures: job.pictures)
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
        encoder.setFragmentTexture(cornerFieldForFrame(), index: 2)
        if !quads.isEmpty {
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: quads.count)
        }
        encoder.endEncoding()
        return true
    }

    /// The continuous corner field when this frame draws a continuous corner (made the first time), else the 1x1
    /// placeholder: a list that never draws one never computes or uploads it.
    private func cornerFieldForFrame() -> MTLTexture {
        guard drawsContinuousCorners else { return noCornerField }
        if cornerField == nil { cornerField = ListContinuousCorner.texture(device) }
        return cornerField ?? noCornerField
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
}
