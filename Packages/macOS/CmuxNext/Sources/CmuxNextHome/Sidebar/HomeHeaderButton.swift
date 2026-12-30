import AppKit
import CmuxNextDesign
import QuartzCore

/// A quiet icon button of the Home list's header (compose, the Unread toggle, the collapsed
/// search), the composer chips' rule: no pill at rest, the theme's soft hover pill under the
/// pointer, the pressed fill while held and nothing else (design/pressed-state.md). The glyph is the theme's secondary
/// text; a toggle that is on draws its filled glyph in the theme's accent, never the system blue.
/// A `glass` button sits on a glass circle its host lays under it (Messages' filter): its glyph
/// is the theme's primary text, as Messages' white glyph on its glass.
final class HomeHeaderButton: ClickableButton {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        @MainActor
        init?(_ color: NSColor, in appearance: NSAppearance) {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.extendedSRGB)
            }
            guard let resolved else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct SymbolSpecKey: Hashable {
        let name: String
        let size: CGFloat
    }

    struct CentredSpec {
        let symbol: NSImage
        let shift: CGPoint?
        let canvas: NSSize
    }

    private static let specCacheLimit = 4
    private let symbol: String
    /// The glyph while `isOn` (a toggle's filled glyph); nil for a plain button.
    private let onSymbol: String?
    /// The button sits on glass: the glyph is the primary text.
    private let glass: Bool
    private(set) lazy var hover = ChromeHover(self, cornerRadius: 0, behindContent: true)
    private var followsPointer = false
    /// A right-click menu (compose: New Chief, Invite).
    var contextMenu: (() -> NSMenu?)?

    /// A toggle's state: the filled glyph in the accent, the hover fill kept under it (`lit`: on
    /// glass the lit and rest glyphs are the same ink, so the fill is what shows it is on), and the
    /// accessibility value.
    var isOn = false {
        didSet {
            guard isOn != oldValue else { return }
            hover.state.lit = isOn
            applyTint()
            setAccessibilityValue(isOn ? 1 : 0)
        }
    }

    /// The glyph's point size; the header shrinks it with the button at narrow widths.
    private(set) var glyphSize: CGFloat = 0
    /// A glyph size that does not follow the button's height (the bare filter on the lights' line:
    /// Messages' 16.5 pt glyph in whatever box fits under the window's top); nil: half the height.
    var fixedGlyphSize: CGFloat? {
        didSet { if fixedGlyphSize != oldValue { renderSymbol() } }
    }
    /// The glyph's symbol name at the last render.
    private(set) var glyphName = ""
    /// The tint the glyph image was built for (`renderSymbol`): the theme's secondary text, the
    /// lit glyph while on.
    private(set) var glyphTint: NSColor?
    private var appliedTintKey: ColorKey?
    private var cachedCentredSpecs: [SymbolSpecKey: CentredSpec] = [:]
    var resolveCentredSpec: @MainActor (String, CGFloat) -> CentredSpec? = HomeHeaderButton.makeCentredSpec
    var onRenderSymbol: (@MainActor () -> Void)?

    init(symbol: String, onSymbol: String? = nil, label: String, identifier: String, glass: Bool = false) {
        self.symbol = symbol
        self.onSymbol = onSymbol
        self.glass = glass
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        setAccessibilityLabel(label)
        setAccessibilityIdentifier(identifier)
        if onSymbol != nil {
            setAccessibilitySubrole(.toggle)
            setAccessibilityValue(0)
        }
        themedToolTip = label
        hover.followPointer(isHoverable: { [weak self] in self?.isEnabled ?? false })
        followsPointer = true
        applyTint()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { false }

    override func layout() {
        super.layout()
        let cornerRadius = Metrics.buttonCornerRadius(fitting: bounds.size)
        if let layer, layer.cornerRadius != cornerRadius { layer.cornerRadius = cornerRadius }
        renderSymbol()
    }

    /// A new size re-renders the glyph at once: the header sets the frame in its own layout pass,
    /// and the glyph must not wait for this button's own `layout()` (live-qa, nightly 3a63d6d: on
    /// some launches no compose or filter glyph drew at all until an appearance switch).
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        renderSymbol()
    }

    /// The glyph image and its tint: half the button's height (14 pt in a 28 pt button), in
    /// `glyphTint`. A new image whenever the size, the glyph or the colour changes, so a theme or
    /// light/dark switch redraws the glyph, never leaving the old drawing (or none) on screen.
    private func renderSymbol() {
        // On the half point: the bare filter's 33 pt box draws Messages' 16.5 pt glyph.
        let size = fixedGlyphSize ?? max(10, (bounds.height).rounded() / 2)
        let name = isOn ? (onSymbol ?? symbol) : symbol
        let tint = performWithTheme { isOn ? Palette.litGlyph : glass ? Palette.textPrimary : Palette.textSecondary }
        let tintKey = ColorKey(tint, in: effectiveAppearance)
        let tintUnchanged = if let tintKey, let appliedTintKey {
            tintKey == appliedTintKey
        } else if tintKey == nil, appliedTintKey == nil {
            tint == glyphTint
        } else {
            false
        }
        guard image == nil || size != glyphSize || name != glyphName || !tintUnchanged else { return }
        glyphSize = size
        glyphName = name
        glyphTint = tint
        appliedTintKey = tintKey
        image = cachedCentredImage(name: name, size: size)
        contentTintColor = tint
        needsDisplay = true
        onRenderSymbol?()
    }

    private func cachedCentredImage(name: String, size: CGFloat) -> NSImage? {
        let key = SymbolSpecKey(name: name, size: size)
        let spec: CentredSpec?
        if let cached = cachedCentredSpecs[key] {
            spec = cached
        } else {
            let computed = resolveCentredSpec(name, size)
            if let computed {
                if cachedCentredSpecs.count >= Self.specCacheLimit {
                    cachedCentredSpecs.removeAll(keepingCapacity: true)
                }
                cachedCentredSpecs[key] = computed
            }
            spec = computed
        }
        return spec.map(Self.wrapCentredImage)
    }

    static func makeCentredSpec(_ name: String, size: CGFloat) -> CentredSpec? {
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: .regular)) else { return nil }
        var proposed = CGRect(origin: .zero, size: symbol.size)
        guard let bitmap = symbol.cgImage(forProposedRect: &proposed, context: nil, hints: nil), let ink = inkBounds(bitmap) else {
            return CentredSpec(symbol: symbol, shift: nil, canvas: symbol.size)
        }
        let scale = CGFloat(bitmap.width) / max(1, symbol.size.width)
        // How far the ink's centre is from the canvas's, in points (x right, y down from the top).
        let dx = (symbol.size.width / 2 - ink.midX / scale).snapped(scale: scale)
        let dy = (symbol.size.height / 2 - ink.midY / scale).snapped(scale: scale)
        // A canvas grown on both sides by the shift, so the moved ink is never clipped.
        let canvas = NSSize(width: symbol.size.width + 2 * abs(dx), height: symbol.size.height + 2 * abs(dy))
        return CentredSpec(symbol: symbol, shift: CGPoint(x: dx, y: dy), canvas: canvas)
    }

    private static func wrapCentredImage(_ spec: CentredSpec) -> NSImage {
        let symbol = spec.symbol
        let dx = spec.shift?.x ?? 0
        let dy = spec.shift?.y ?? 0
        let result = NSImage(size: spec.canvas, flipped: true) { _ in
            symbol.draw(in: NSRect(x: abs(dx) + dx, y: abs(dy) + dy, width: symbol.size.width, height: symbol.size.height),
                        from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            return true
        }
        result.isTemplate = true
        return result
    }

    /// Symbol `name` at `size` with what it draws centred in its canvas, as a template (the tint
    /// still applies). SF Symbols centre their layout box, not their ink: compose's pencil tip
    /// lifts its box, so its square sat 1.75 pt below the other header glyphs. A new image
    /// per call (only when the size, glyph or tint changes), so the button always redraws
    /// (https://github.com/manaflow-ai/cmux/pull/24199).
    static func centredSymbol(_ name: String, size: CGFloat) -> NSImage? {
        makeCentredSpec(name, size: size).map(wrapCentredImage)
    }

    private nonisolated static let deviceGraySpace = CGColorSpaceCreateDeviceGray()

    /// The pixel rect (origin top-left) of `image`'s visible pixels, nil when it draws nothing.
    static func inkBounds(_ image: CGImage) -> CGRect? {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: deviceGraySpace,
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            // The glyph's ink over white: a drawn pixel is a dark one.
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            for x in 0..<width where pixels[y * width + x] < 224 {
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= 0 else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    /// The glyph's colour in the view's theme scope (also on a theme or appearance change): the
    /// image is rebuilt in it.
    func applyTint() {
        renderSymbol()
        hover.refresh(animated: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTint()
    }

    /// A move into a window can change the scope (`performWithTheme` resolves through the window).
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTint()
    }

    /// Shown again (itself or an ancestor): a theme change while hidden is drawn now, even one whose
    /// repaint never reached this button.
    override func viewDidUnhide() {
        super.viewDidUnhide()
        applyTint()
    }

    override var isEnabled: Bool {
        didSet { if followsPointer, isEnabled != oldValue { hover.pointer?.refresh() } }
    }

    /// The press: the pressed fill, gone on release. The glyph never moves or shrinks.
    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        setPressed(true)
        defer { setPressed(false) }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? { NSMenu.withoutSystemItems(contextMenu?() ?? super.menu(for: event)) }

    private func setPressed(_ pressed: Bool) {
        hover.state.pressed = pressed
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// `debug.home.sidebar_fixture`: whether the glyph can show (shown, a frame, an image and
    /// its point size, the tint as sRGB components, the backing layer's drawn contents).
    var debugState: [String: Any] {
        let tint = contentTintColor?.usingColorSpace(.sRGB)
        return ["id": accessibilityIdentifier(), "hidden": isHidden,
                "frame": [frame.minX, frame.minY, frame.width, frame.height].map(Double.init),
                "image": image != nil, "glyphSize": Double(glyphSize), "glyph": glyphName,
                "tint": tint.map { [$0.redComponent, $0.greenComponent, $0.blueComponent, $0.alphaComponent].map(Double.init) } ?? NSNull(),
                "appearance": effectiveAppearance.name.rawValue,
                "layerContents": layer?.contents != nil, "needsDisplay": needsDisplay]
    }
    #endif
}

private extension CGFloat {
    /// Rounded to the nearest device pixel at `scale` (pixels per point).
    func snapped(scale: CGFloat) -> CGFloat { scale > 0 ? (self * scale).rounded() / scale : self }
}
