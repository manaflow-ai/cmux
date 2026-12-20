#if os(macOS)
import AppKit
import CmuxMetalTranscriptCore
import QuartzCore

/// The Mac host: an NSView backed by a CAMetalLayer, redrawn on the display's own link (120 Hz on ProMotion) and
/// only while something changes. Wheel and trackpad scrolling (with the system's momentum), click-drag selection,
/// double-click word and triple-click block selection, Copy, links, and a VoiceOver element per visible item.
public final class MetalTranscriptNSView: NSView {
    public let surface: TranscriptSurface
    public var onOpenLink: ((URL) -> Void)?
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    private var link: CADisplayLink?
    private var idleTicks = 0
    private var dragAnchor: TranscriptPosition?
    private var mouseDownPoint: CGPoint?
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

    private func startLink() {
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

    // MARK: Input

    override public func scrollWheel(with event: NSEvent) {
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 16
        surface.scroll(by: -Double(delta))
        startLink()
    }

    override public func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        mouseDownPoint = point
        switch event.clickCount {
        case 2: surface.selectWord(at: point); dragAnchor = nil
        case 3: surface.selectBlock(at: point); dragAnchor = nil
        default:
            dragAnchor = surface.viewport.position(at: point)
            surface.selection = nil
        }
        setNeedsRedraw()
    }

    override public func mouseDragged(with event: NSEvent) {
        guard let anchor = dragAnchor else { return }
        var point = convert(event.locationInWindow, from: nil)
        // Dragging past an edge scrolls.
        if point.y < 0 { surface.scroll(by: Double(point.y)); point.y = 0 }
        if point.y > bounds.height { surface.scroll(by: Double(point.y - bounds.height)); point.y = bounds.height }
        if let focus = surface.viewport.position(at: point) {
            surface.selection = TranscriptSelection(anchor: anchor, focus: focus)
        }
        setNeedsRedraw()
    }

    override public func mouseUp(with event: NSEvent) {
        defer { dragAnchor = nil; mouseDownPoint = nil }
        let point = convert(event.locationInWindow, from: nil)
        guard event.clickCount == 1, let down = mouseDownPoint, hypot(point.x - down.x, point.y - down.y) < 3,
              let url = surface.link(at: point) else { return }
        if let onOpenLink { onOpenLink(url) } else { NSWorkspace.shared.open(url) }
    }

    @objc public func copy(_ sender: Any?) {
        guard let text = surface.selectedText else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc public override func selectAll(_ sender: Any?) {
        let count = surface.document.blockCount
        guard count > 0 else { return }
        let last = surface.document.displayText(count - 1) as NSString
        surface.selection = TranscriptSelection(anchor: TranscriptPosition(block: 0, index: 0),
                                                focus: TranscriptPosition(block: count - 1, index: last.length))
        setNeedsRedraw()
    }

    override public func resetCursorRects() {
        addCursorRect(bounds, cursor: .iBeam)
    }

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
