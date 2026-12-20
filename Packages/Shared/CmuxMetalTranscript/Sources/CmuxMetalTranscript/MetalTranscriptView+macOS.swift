#if os(macOS)
import AppKit
import CmuxMetalTranscriptCore
import QuartzCore

/// The Mac host: an NSView backed by a CAMetalLayer, redrawn on the display's own link (120 Hz on ProMotion) and
/// only while something changes. Wheel and trackpad scrolling (with the system's momentum), selection as a web
/// page does it (MetalTranscriptView+macOSInput.swift), links, and a VoiceOver element per visible item.
public final class MetalTranscriptNSView: NSView {
    public let surface: TranscriptSurface
    public var onOpenLink: ((URL) -> Void)?
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    private var link: CADisplayLink?
    private var idleTicks = 0
    // Pointer state (MetalTranscriptView+macOSInput.swift).
    var mouseDownPoint: CGPoint?
    /// Where the pointer is during a selection drag, in view coordinates (the display link autoscrolls from it).
    var dragPointer: CGPoint?
    /// A press that landed inside the selection: a drag carries the text out, a click clears the selection.
    var pressedInsideSelection = false
    var pointerTracking: NSTrackingArea?
    private var accessibilityCache: [NSAccessibilityElement] = []

    public init?(metrics: TranscriptMetrics = .mac, presenter: TranscriptPresenter = DefaultTranscriptPresenter()) {
        GlyphAtlas.iconSource = GlyphAtlas.iconSource ?? symbolImage
        guard let surface = TranscriptSurface(metrics: metrics, scale: NSScreen.main?.backingScaleFactor ?? 2,
                                              presenter: presenter) else {
            return nil
        }
        self.surface = surface
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        surface.configure(metalLayer)
        surface.onFrame = { [weak self] in self?.accessibilityCache = [] }
        // Background layout can land after the link paused (idle) and move the viewport (following the bottom,
        // keeping the anchor): wake the link to draw it, as the phone view does.
        let landed = surface.viewport.onBackgroundLayout
        surface.viewport.onBackgroundLayout = { [weak self] in
            landed?()
            self?.startLink()
        }
        updatePalette()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override public func makeBackingLayer() -> CALayer { CAMetalLayer() }
    override public var isFlipped: Bool { true }
    override public var acceptsFirstResponder: Bool { true }
    override public var isOpaque: Bool { true }

    // MARK: Frame loop

    /// Marks the transcript changed and wakes the display link.
    public func setNeedsRedraw() {
        surface.setNeedsDraw()
        startLink()
    }

    func startLink() {
        if link == nil, window != nil {
            let link = displayLink(target: self, selector: #selector(tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        link?.isPaused = false
        idleTicks = 0
    }

    @objc private func tick(_ link: CADisplayLink) {
        refreshInterval = link.targetTimestamp - link.timestamp
        onTick?(link)
        if let pointer = dragPointer { surface.autoscroll(pointer: pointer, frameSeconds: link.targetTimestamp - link.timestamp) }
        if surface.drawIfNeeded(layer: metalLayer, showsIndicator: true) {
            idleTicks = 0
        } else {
            idleTicks += 1
            // Nothing changed for a few frames: stop waking up (an idle transcript costs no CPU).
            if idleTicks > 4 { link.isPaused = true }
        }
    }

    /// The display's refresh interval as of the last tick (the bench reads it).
    public private(set) var refreshInterval: CFTimeInterval = 1.0 / 120
    /// Called on every display-link tick before drawing (the bench drives scrolling and streaming from it).
    public var onTick: ((CADisplayLink) -> Void)? {
        didSet { if onTick != nil { startLink() } }
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            link?.invalidate()
            link = nil
        } else {
            updateScale()
            setNeedsRedraw()
        }
    }

    override public func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateScale()
    }

    private func updateScale() {
        let scale = window?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        setNeedsRedraw()
    }

    override public func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let scale = metalLayer.contentsScale
        metalLayer.drawableSize = CGSize(width: max(1, newSize.width * scale), height: max(1, newSize.height * scale))
        surface.resize(width: newSize.width, height: newSize.height)
        setNeedsRedraw()
        // A live resize draws in the same pass, so the transcript never shows a stretched frame.
        if inLiveResize { surface.drawIfNeeded(layer: metalLayer, showsIndicator: false) }
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updatePalette()
    }

    private func updatePalette() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        surface.setDark(dark)
        setNeedsRedraw()
    }

    // MARK: Content (pass-throughs that also wake the frame loop)

    public func setItems(_ items: [TranscriptItem]) { surface.setItems(items); setNeedsRedraw() }
    public func append(_ items: [TranscriptItem]) { surface.append(items); setNeedsRedraw() }
    public func appendText(_ text: [UInt8]) { surface.appendText(text); setNeedsRedraw() }
    public func replaceItem(at index: Int, with item: TranscriptItem) { surface.replaceItem(at: index, with: item); setNeedsRedraw() }
    public func scrollToBottom() { surface.viewport.scrollToBottom(); setNeedsRedraw() }

    // Input (pointer, selection, menus, Look Up, Services): MetalTranscriptView+macOSInput.swift.

    // MARK: Accessibility

    override public func isAccessibilityElement() -> Bool { true }
    override public func accessibilityRole() -> NSAccessibility.Role? { .list }
    override public func accessibilityLabel() -> String? { "Transcript" }

    override public func accessibilityChildren() -> [Any]? {
        if accessibilityCache.isEmpty {
            accessibilityCache = surface.accessibilityItems(width: bounds.width).map { item in
                let element = NSAccessibilityElement()
                element.setAccessibilityRole(.staticText)
                element.setAccessibilityLabel(item.label)
                element.setAccessibilityParent(self)
                element.setAccessibilityValue(item.label)
                // Parent space is the view's (flipped) coordinates turned upright.
                element.setAccessibilityFrameInParentSpace(
                    NSRect(x: item.frame.minX, y: bounds.height - item.frame.maxY, width: item.frame.width,
                           height: item.frame.height))
                return element
            }
        }
        return accessibilityCache
    }
}

/// An SF Symbol (or asset) as a mask image at a size in points, for the atlas.
private func symbolImage(_ name: String, _ size: CGSize, _ scale: CGFloat) -> CGImage? {
    let configuration = NSImage.SymbolConfiguration(pointSize: size.height * 0.9, weight: .regular)
    guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(configuration) ?? NSImage(named: name) else { return nil }
    let pixels = CGSize(width: ceil(size.width * scale), height: ceil(size.height * scale))
    var rect = CGRect(origin: .zero, size: pixels)
    guard let context = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                      | CGBitmapInfo.byteOrder32Little.rawValue),
          let image = symbol.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
    let aspect = CGFloat(image.width) / max(1, CGFloat(image.height))
    var drawn = CGSize(width: pixels.height * aspect, height: pixels.height)
    if drawn.width > pixels.width { drawn = CGSize(width: pixels.width, height: pixels.width / aspect) }
    context.draw(image, in: CGRect(x: (pixels.width - drawn.width) / 2, y: (pixels.height - drawn.height) / 2,
                                   width: drawn.width, height: drawn.height))
    return context.makeImage()
}
#endif
