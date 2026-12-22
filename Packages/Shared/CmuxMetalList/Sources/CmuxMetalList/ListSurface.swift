// Pattern source: CmuxMetalTranscript/Sources/CmuxMetalTranscript/TranscriptSurface.swift (feat-cmux-next-metal-transcript):
// what the Mac and phone views share, so the views only turn platform events into calls on this.
import CmuxMetalListCore
import CoreGraphics
import Foundation
import Metal
import QuartzCore

/// What the Mac and phone views share: the engine (rows, layout cache, motion, drag geometry), the renderer, and
/// the redraw bookkeeping. Also usable headless: `renderImage` draws rows offscreen (tests, previews).
public final class ListSurface {
    public let engine: ListLayoutEngine
    let renderer: ListRenderer
    public var stats: ListFrameStats { renderer.stats }
    /// Frames that waited a tick because every drawable was in use (`ListDrawableGate`).
    public private(set) var framesDeferred = 0
    /// What every frame is drawn with (the renderer takes it with each frame, on whichever thread draws it).
    var settings: ListRenderSettings
    /// The queue that draws frames when `rendersOffMain` is on.
    private(set) var renderQueue: ListRenderQueue?

    /// Draws frames on a serial queue of the surface's own instead of the main thread (default off; the Mac sidebar
    /// turns it on). The main thread makes each frame and hands it over; the queue builds the quads, encodes, takes a
    /// drawable and presents. At most one frame waits: a newer one replaces it (`framesDropped`). Statistics then count
    /// the main thread's part of each frame. Host images and symbols are still asked for on the main thread (so a host's
    /// `imageProvider` runs there, as before), and `renderImage` draws on the queue and waits for it.
    public var rendersOffMain = false {
        didSet {
            guard rendersOffMain != oldValue else { return }
            if rendersOffMain {
                let queue = ListRenderQueue(renderer: renderer)
                queue.onLost = { [weak self] job in
                    DispatchQueue.main.async { self?.frameLost(job.frame) }
                }
                renderQueue = queue
            } else {
                // The renderer is the main thread's again only once the queue has drawn what it holds.
                renderQueue?.waitUntilIdle()
                renderQueue = nil
            }
        }
    }

    /// Presents each frame drawn on the main thread inside its Core Animation transaction (default off): the frame then
    /// shows in the same screen update as the views that turn moved. A host whose own views move with the list's rows
    /// (the Mac sidebar's hovered, live and stuck rows) turns it on. Frames drawn on the render queue are presented by
    /// their command buffer, out of step with the transaction.
    public var presentsWithTransaction = false

    /// Frames handed to the render queue that a newer one replaced before they were drawn.
    public var framesDropped: Int { renderQueue?.framesDropped ?? 0 }
    /// Set while a bench or a gesture moves the list, so frame statistics count presented frames.
    public var inMotion = false
    /// After each drawn frame (accessibility, the host's overlays).
    public var onFrame: ((ListFrame) -> Void)?
    /// A frame was lost and is due again: the view runs its frame loop (`frameLost`).
    public var onFrameDue: (() -> Void)?
    /// Frames the renderer took and could not draw, each then drawn again (`frameLost`).
    public private(set) var framesLost = 0
    /// The longest wait for a drawable and the waits over 50 ms since the last call (`ListDrawableGate.waited`).
    public func takeDrawableWaits() -> (longestMs: Double, over50: Int) { renderer.drawables.takeWaits() }
    public private(set) var scale: CGFloat

    /// Nil when the device has no Metal.
    public init?(presenter: ListRowPresenter, motion: ListMotion = .default, scale: CGFloat,
                 fonts: ListFontRegistry = ListFontRegistry()) {
        guard let renderer = ListRenderer(fonts: fonts, scale: scale) else { return nil }
        self.renderer = renderer
        self.scale = scale
        engine = ListLayoutEngine(presenter: presenter, motion: motion, fonts: fonts)
        settings = ListRenderSettings(background: nil,
                                      debugOverlay: ProcessInfo.processInfo.environment["CMUX_METAL_LIST_DEBUG"] == "1",
                                      fontSmoothing: renderer.atlas.fontSmoothing)
    }

    /// The clear colour; nil (the default) is transparent, for a list over a material.
    public var backgroundColor: ListColor? {
        get { settings.background }
        set { settings.background = newValue; engine.setNeedsDisplay() }
    }

    /// The Mac's font smoothing (AppKit's text weight); off on iOS. A change rasterizes glyphs again.
    public var fontSmoothing: Bool {
        get { settings.fontSmoothing }
        set {
            guard newValue != settings.fontSmoothing else { return }
            settings.fontSmoothing = newValue
            engine.setNeedsDisplay()
        }
    }

    /// Row bounds and synchronous layouts drawn over the list (`CMUX_METAL_LIST_DEBUG=1`).
    public var debugOverlay: Bool {
        get { settings.debugOverlay }
        set { settings.debugOverlay = newValue; engine.setNeedsDisplay() }
    }

    /// SF Symbol rasterizer (the hosts set the platform's).
    var symbolSource: ((ListSymbol, CGFloat) -> CGImage?)? {
        get { renderer.atlas.symbolSource }
        set { renderer.atlas.symbolSource = newValue }
    }

    /// A host image for `image(_:in:)` primitives by key (nil removes it). Host images are a least-recently-drawn
    /// cache under `imageCacheLimits`: one no row has drawn for a while can be evicted, and is asked for again from
    /// `imageProvider` when a row draws it.
    public func setImage(_ image: CGImage?, forKey key: String) {
        renderer.atlas.setImage(image, forKey: key)
        engine.setNeedsDisplay()
    }

    /// Makes the host image for a key the cache does not hold (never set, or evicted), on the main thread while a
    /// frame is built; nil draws nothing. With a provider a host need not call `setImage` at all.
    public var imageProvider: ((String) -> CGImage?)? {
        get { renderer.atlas.imageProvider }
        set { renderer.atlas.imageProvider = newValue }
    }

    /// The most bytes (decoded, `bytesPerRow * height`) and images the host image cache keeps (default 64 MB and
    /// 1,024 images). Images the frame being drawn uses are never evicted.
    public var imageCacheLimits: ListLRUCache<String, CGImage>.Limits {
        get { renderer.atlas.hostImages.limits }
        set { renderer.atlas.hostImages.limits = newValue }
    }

    /// What the host image cache holds now, and how many images it has evicted.
    public var imageCacheUsage: (bytes: Int, count: Int, evictions: Int) {
        let cache = renderer.atlas.hostImages
        return (cache.totalCost, cache.count, cache.evictions)
    }

    func configure(_ layer: CAMetalLayer) { renderer.configure(layer, background: settings.background) }

    public func setScale(_ newScale: CGFloat) {
        guard newScale != scale else { return }
        scale = newScale
        engine.setViewport(width: engine.width, height: engine.viewportHeight, scale: newScale)
    }

    /// Whether a frame is due: something changed or moves.
    public var wantsFrame: Bool { engine.needsDisplay || engine.isAnimating || inMotion }

    /// Draws a frame when one is due. Returns whether it drew. Off the main thread (`rendersOffMain`) the frame is
    /// handed to the render queue; `synchronously` then waits for it to be presented (a live resize, which must not
    /// show a stretched frame).
    @discardableResult
    public func drawIfNeeded(layer: CAMetalLayer, now: CFTimeInterval, synchronously: Bool = false) -> Bool {
        guard wantsFrame else { return false }
        let started = CACurrentMediaTime()
        // Every drawable in use: the layer's next one would block until the screen lets one go. The frame waits a tick
        // (still due, so the frame loop keeps running) and the main thread takes its events meanwhile.
        guard renderer.drawables.isOpen(now: started) else {
            framesDeferred += 1
            return true
        }
        let frame = engine.frame(at: now)
        if let renderQueue {
            let job = ListRenderJob(frame: frame, scale: scale, settings: settings, pictures: .resolved(pictures(for: frame)),
                                    started: started, active: inMotion, recordsFrame: false)
            if layer.presentsWithTransaction { layer.presentsWithTransaction = false }
            renderQueue.submit(job, layer: layer)
            if synchronously { renderQueue.waitUntilIdle() }
            stats.recordFrame(started: started, cpuMs: (CACurrentMediaTime() - started) * 1000, frame: frame,
                              quads: renderQueue.quadCount)
        } else {
            let inTransaction = presentsWithTransaction
            if layer.presentsWithTransaction != inTransaction { layer.presentsWithTransaction = inTransaction }
            if !renderer.draw(ListRenderJob(frame: frame, scale: scale, settings: settings, started: started,
                                            active: inMotion, inTransaction: inTransaction), layer: layer) {
                frameLost(frame)
            }
        }
        onFrame?(frame)
        return true
    }

    /// A frame the renderer took found no drawable to draw into: the screen still shows the frame before it, and the
    /// engine had marked it drawn, so nothing would draw it again until the next change. It is due again. With the
    /// frames drawn off the main thread (2ccd449f) the bench's still of a pose that scrolled back to the top kept the
    /// frame before the scroll, rows 4 pt up (pins still on cmux23, r19: 13.8% of pixels over 8, 0.16% in r16). A list
    /// with no size draws nothing, and is not asked again.
    func frameLost(_ frame: ListFrame) {
        framesLost += 1
        guard frame.viewportSize.width > 0, frame.viewportSize.height > 0 else { return }
        engine.setNeedsDisplay()
        onFrameDue?()
    }

    // MARK: Offscreen

    /// Draws the current frame (or `frame`) offscreen at the surface's scale, as a CGImage (sRGB, premultiplied). Off
    /// the main thread it draws on the render queue, after the frames handed to it, and waits.
    public func renderImage(_ frame: ListFrame? = nil) -> CGImage? {
        let frame = frame ?? engine.probeFrame(at: engine.now)
        let width = Int((frame.viewportSize.width * scale).rounded()), height = Int((frame.viewportSize.height * scale).rounded())
        var job = ListRenderJob(frame: frame, scale: scale, settings: settings)
        let texture: MTLTexture?
        if let renderQueue {
            job.pictures = .resolved(pictures(for: frame))
            let renderer = renderer
            texture = renderQueue.sync { renderer.renderOffscreen(job, pixelWidth: width, pixelHeight: height) }
        } else {
            texture = renderer.renderOffscreen(job, pixelWidth: width, pixelHeight: height)
        }
        return texture.flatMap(Self.image)
    }

    /// One row drawn alone at its own size (a context menu's preview, a drag image).
    public func renderRow(_ id: String) -> CGImage? {
        guard let row = engine.lastFrame.rows.first(where: { $0.id == id && $0.index != nil }) else { return nil }
        var alone = row
        alone.origin = .zero
        alone.opacity = 1
        alone.scale = 1
        alone.isLifted = false
        alone.under = []
        var frame = ListFrame()
        frame.rows = [alone]
        frame.time = engine.now
        frame.viewportSize = CGSize(width: row.display.key.width, height: row.display.height)
        return renderImage(frame)
    }

    /// Reads a BGRA texture back into a CGImage.
    static func image(_ texture: MTLTexture) -> CGImage? {
        let width = texture.width, height = texture.height, rowBytes = width * 4
        var bytes = [UInt8](repeating: 0, count: rowBytes * height)
        texture.getBytes(&bytes, bytesPerRow: rowBytes, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                       space: ListGlyphAtlas.sRGB,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue
                           | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    // MARK: Bench

    /// Starts recording a bench phase.
    public func beginPhase() {
        stats.begin(counters: engine.counters)
        inMotion = true
    }

    /// Ends a bench phase into `record`.
    public func endPhase(into record: inout ListBenchRecord, refreshInterval: Double) {
        inMotion = false
        stats.end(into: &record, refreshInterval: refreshInterval, counters: engine.counters)
    }
}
