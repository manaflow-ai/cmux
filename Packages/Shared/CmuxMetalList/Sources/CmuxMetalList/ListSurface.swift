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
    /// Set while a bench or a gesture moves the list, so frame statistics count presented frames.
    public var inMotion = false
    /// After each drawn frame (accessibility, the host's overlays).
    public var onFrame: ((ListFrame) -> Void)?
    public private(set) var scale: CGFloat
    /// The renderer's own state changed (colour, glyphs, images, scale, layer) or the last frame was not presented:
    /// the next frame draws even when it places what the screen shows.
    private var mustDraw = true

    /// Nil when the device has no Metal. `pipelines`: the host's shader cache, shared by its lists (one compile
    /// per device); by default the list compiles its own.
    public init?(presenter: ListRowPresenter, motion: ListMotion = .default, scale: CGFloat,
                 fonts: ListFontRegistry = ListFontRegistry(), pipelines: ListPipelineCache = ListPipelineCache()) {
        guard let renderer = ListRenderer(fonts: fonts, scale: scale, pipelines: pipelines) else { return nil }
        self.renderer = renderer
        self.scale = scale
        engine = ListLayoutEngine(presenter: presenter, motion: motion, fonts: fonts)
        renderer.debugOverlay = ProcessInfo.processInfo.environment["CMUX_METAL_LIST_DEBUG"] == "1"
    }

    /// The clear colour; nil (the default) is transparent, for a list over a material.
    public var backgroundColor: ListColor? {
        get { renderer.background }
        set { renderer.background = newValue; mustDraw = true; engine.setNeedsDisplay() }
    }

    /// The Mac's font smoothing (AppKit's text weight); off on iOS. A change rasterizes glyphs again.
    public var fontSmoothing: Bool {
        get { renderer.atlas.fontSmoothing }
        set {
            guard newValue != renderer.atlas.fontSmoothing else { return }
            renderer.atlas.fontSmoothing = newValue
            renderer.atlas.reset()
            mustDraw = true
            engine.setNeedsDisplay()
        }
    }

    /// Row bounds and synchronous layouts drawn over the list (`CMUX_METAL_LIST_DEBUG=1`).
    public var debugOverlay: Bool {
        get { renderer.debugOverlay }
        set { renderer.debugOverlay = newValue; mustDraw = true; engine.setNeedsDisplay() }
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
        mustDraw = true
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

    func configure(_ layer: CAMetalLayer) {
        renderer.configure(layer)
        mustDraw = true
    }

    public func setScale(_ newScale: CGFloat) {
        guard newScale != scale else { return }
        scale = newScale
        mustDraw = true
        engine.setViewport(width: engine.width, height: engine.viewportHeight, scale: newScale)
    }

    /// Whether a frame is due: something changed or moves.
    public var wantsFrame: Bool { engine.needsDisplay || engine.isAnimating || inMotion }

    /// Draws a frame when one is due. Returns whether it drew.
    @discardableResult
    public func drawIfNeeded(layer: CAMetalLayer, now: CFTimeInterval) -> Bool {
        guard wantsFrame else { return false }
        let started = CACurrentMediaTime()
        let shown = engine.lastFrame
        let frame = engine.frame(at: now)
        if !mustDraw, Self.drawsAlike(shown, frame) {
            // Only what nobody sees changed (the content's height below the screen, an inset): the screen keeps the
            // frame it shows. The iPhone list's open drew such a frame (1.1 ms, its p95 frame, 2026-12-22).
            renderer.stats.recordSkipped()
            onFrame?(frame)
            return true
        }
        mustDraw = !renderer.draw(frame, layer: layer, scale: scale, started: started, laidOut: CACurrentMediaTime(),
                                  active: inMotion)
        onFrame?(frame)
        return true
    }

    /// Whether `next` draws exactly what `shown` drew: the same rows with the same drawings at the same places, the
    /// same highlights, nothing in motion or timed (a spinner).
    static func drawsAlike(_ shown: ListFrame, _ next: ListFrame) -> Bool {
        guard !next.rows.isEmpty, shown.viewportSize == next.viewportSize, shown.offset == next.offset,
              !shown.hasSpinner, !next.hasSpinner, shown.reducedMotion == next.reducedMotion,
              shown.rows.count == next.rows.count, shown.highlights.count == next.highlights.count else { return false }
        for (a, b) in zip(shown.highlights, next.highlights) {
            guard a.kind == b.kind, a.rowID == b.rowID, a.highlight == b.highlight, a.opacity == b.opacity else { return false }
        }
        for (a, b) in zip(shown.rows, next.rows) {
            guard a.id == b.id, a.index == b.index, a.display === b.display, a.origin == b.origin, a.opacity == b.opacity,
                  a.scale == b.scale, a.isLifted == b.isLifted, a.hidden == b.hidden, a.overrides.isEmpty,
                  b.overrides.isEmpty, a.fadingOut.isEmpty, b.fadingOut.isEmpty, a.under.isEmpty, b.under.isEmpty
            else { return false }
        }
        return true
    }

    // MARK: Offscreen

    /// Draws the current frame (or `frame`) offscreen at the surface's scale, as a CGImage (sRGB, premultiplied).
    public func renderImage(_ frame: ListFrame? = nil) -> CGImage? {
        let frame = frame ?? engine.frame(at: engine.now)
        let width = Int((frame.viewportSize.width * scale).rounded()), height = Int((frame.viewportSize.height * scale).rounded())
        guard let texture = renderer.renderOffscreen(frame, pixelWidth: width, pixelHeight: height, scale: scale) else {
            return nil
        }
        return Self.image(texture)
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
