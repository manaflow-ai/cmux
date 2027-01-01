public import AppKit
import CmuxNextDesign

/// The "Experiment on · #43543" mark at the sidebar's bottom-left (webviews gallery
/// `ui.customize-experiments.mark`), drawn by ``CustomizeExperiments/makeMark(open:)``: it shows while an
/// unmerged pull request's pages are on in this app (`cmux customize use pr:N`) and is hidden, laying
/// out nothing, otherwise. A click on its line opens Settings > Personalization > Customization Library;
/// its Turn Off turns every such entry off through the bundled CLI.
///
/// It is native on purpose: a PR's pages can break any page, Settings included, and the way out must not
/// be drawn by the experiment (Leo, 2026-11-14: "I want people to not accidentally soft lock themselves
/// and like have good recovery options"). It floats over the sidebar on app health's chip (the sidebar
/// cards' veil, caption text, the chip radius; design/app-health.md), never in the footer row's flow
/// (SidebarFooterBand.placeExperimentsMark). No motion.
@MainActor
public final class CustomizeExperimentsMarkView: NSView {
    struct LayoutKey: Equatable {
        let width: CGFloat
        let height: CGFloat
        let line: String?
        let buttonTitle: String
        let buttonHeight: CGFloat
        let font: NSFont?
        let space1: CGFloat
        let space2: CGFloat
        let cornerRadius: CGFloat
        let scale: CGFloat
    }

    /// The press on the line.
    var onOpen: (() -> Void)?
    /// The press on Turn Off.
    var onTurnOff: (@MainActor () -> Void)?
    /// The line drawn, nil while hidden.
    public private(set) var line: String?

    private let glass = CardSurfaceView() // concentric-allow: a chip, not a card: it rounds as app health's chip it stacks with (`layout()`)
    private let glyph = NSImageView()
    private let label = ChromeLabel(labelWithString: "")
    let button = QuietTextButton()
    static let glyphSide: CGFloat = 10
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private static let flaskImage: NSImage? = NSImage(systemSymbolName: "flask", accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: glyphSide, weight: TypeScale.regular))
    private(set) var cachedLayoutKey: LayoutKey?
    private var appliedColorKey: ColorKey?
    var onApplyColors: (@MainActor () -> Void)?

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        addSubview(glass)
        glyph.image = Self.flaskImage
        glyph.setAccessibilityElement(false)
        addSubview(glyph)
        label.font = Typography.caption
        // A narrow sidebar cuts the middle, so both what it is and which PR stay ("Experim…#43543").
        label.lineBreakMode = .byTruncatingMiddle
        label.setAccessibilityElement(false)
        addSubview(label)
        button.onPress = { [weak self] in self?.onTurnOff?() }
        button.setAccessibilityIdentifier("cmux.sidebar.experiments.turnOff")
        addSubview(button)
        isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityIdentifier("cmux.sidebar.experiments")
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Shows `line` with `help` as its tooltip and `turnOff` as its button; nil hides the mark.
    func show(line: String?, help: String, turnOff: String) {
        guard line != self.line else { return }
        self.line = line
        cachedLayoutKey = nil
        label.stringValue = line ?? ""
        themedToolTip = line == nil ? nil : help
        setAccessibilityLabel(line.map { "\($0). \(help)" })
        button.configure(title: turnOff)
        isHidden = line == nil
        superview?.needsLayout = true
    }

    private var inset: CGFloat { Metrics.space2 }

    override public var fittingSize: NSSize {
        let text = label.fittingSize
        let height = max(text.height + 2 * Metrics.space1, QuietTextButton.height)
        return NSSize(width: inset + Self.glyphSide + Metrics.space1 + text.width + Metrics.space1 + button.fittingWidth + Metrics.space1,
                      height: height)
    }

    override public func layout() {
        super.layout()
        let radius = Metrics.chipCornerRadius(height: bounds.height)
        let key = LayoutKey(
            width: bounds.width,
            height: bounds.height,
            line: line,
            buttonTitle: button.title,
            buttonHeight: QuietTextButton.height,
            font: label.font,
            space1: Metrics.space1,
            space2: Metrics.space2,
            cornerRadius: radius,
            scale: window?.backingScaleFactor ?? 2
        )
        guard cachedLayoutKey != key else { return }
        cachedLayoutKey = key
        if glass.frame != bounds { glass.frame = bounds }
        if glass.cornerRadius != radius { glass.cornerRadius = radius } // radius-allow: the chip's glass, app health's chip shape; Turn Off rounds as a tab // concentric-allow: matches app health's chip beside it
        let side = Self.glyphSide
        let glyphFrame = NSRect(x: inset, y: (bounds.height - side) / 2, width: side, height: side)
        if glyph.frame != glyphFrame { glyph.frame = glyphFrame }
        let width = button.fittingWidth, height = QuietTextButton.height
        let buttonFrame = NSRect(x: bounds.width - Metrics.space1 - width, y: (bounds.height - height) / 2, width: width, height: height)
        if button.frame != buttonFrame { button.frame = buttonFrame }
        let x = glyphFrame.maxX + Metrics.space1
        let text = label.fittingSize.height
        let labelFrame = NSRect(x: x, y: (bounds.height - text) / 2, width: max(0, buttonFrame.minX - Metrics.space1 - x), height: text)
        if label.frame != labelFrame { label.frame = labelFrame }
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        performWithTheme {
            let color = Palette.textSecondary
            let key = ColorKey(color)
            if let key, appliedColorKey == key { return }
            if label.textColor != color { label.textColor = color }
            if glyph.contentTintColor != color { glyph.contentTintColor = color }
            appliedColorKey = key
            onApplyColors?()
        }
    }

    /// Turn Off takes its own clicks; the rest of the chip is the line's. A hidden mark takes none.
    override public func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit === button || hit.isDescendant(of: button) ? hit : self
    }

    override public var mouseDownCanMoveWindow: Bool { false }
    override public func mouseDown(with event: NSEvent) {}

    override public func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onOpen?()
    }

    override public func accessibilityPerformPress() -> Bool {
        onOpen?()
        return onOpen != nil
    }
}

/// The mark's Turn Off, as the sidebar cards' quiet text buttons (their "Hide"): caption text in the
/// secondary color, primary with the hover fill under the pointer, a button for VoiceOver and Full
/// Keyboard Access. A mouse click never takes the keyboard focus: the mark hides after it.
@MainActor
final class QuietTextButton: NSView {
    struct FittingWidthKey: Equatable {
        let title: String
        let font: NSFont
        let space1: CGFloat
        let scale: CGFloat
    }

    var onPress: (() -> Void)?
    private let label = ChromeLabel(labelWithString: "")
    private var isHovered = false { didSet { if isHovered != oldValue { needsDisplay = true } } }
    private var isPressed = false { didSet { if isPressed != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct MeasureCache {
        let title: String
        let font: NSFont
        let width: CGFloat
        let height: CGFloat
    }

    private struct LayerColorKey: Equatable {
        let background: ColorKey
        let text: ColorKey
    }

    private(set) var cachedFittingWidth: (key: FittingWidthKey, width: CGFloat)?
    private var cachedMeasure: MeasureCache?
    private var cachedLayout: (width: CGFloat, height: CGFloat, title: String, font: NSFont, radius: CGFloat, space1: CGFloat, scale: CGFloat)?
    private var appliedLayerKey: LayerColorKey?
    var measureLabel: @MainActor (ChromeLabel) -> (width: CGFloat, height: CGFloat) = {
        (ceil($0.naturalSize.width), ceil($0.intrinsicContentSize.height))
    }
    var onApplyLayer: (@MainActor () -> Void)?

    var title: String { label.stringValue }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        label.lineBreakMode = .byClipping
        label.maximumNumberOfLines = 1
        label.setAccessibilityElement(false)
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    nonisolated override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    static var font: NSFont { Typography.caption }
    static var height: CGFloat { ceil(font.boundingRectForFont.height) + Metrics.space1 }

    func configure(title: String) {
        guard title != label.stringValue else { return }
        label.stringValue = title
        cachedFittingWidth = nil
        cachedMeasure = nil
        cachedLayout = nil
        setAccessibilityLabel(title)
        needsLayout = true
        needsDisplay = true
    }

    private func measuredMetrics() -> (width: CGFloat, height: CGFloat) {
        let font = Self.font
        if label.font != font { label.font = font }
        let title = label.stringValue
        if let cached = cachedMeasure, cached.title == title, cached.font == font {
            return (cached.width, cached.height)
        }
        let measured = measureLabel(label)
        cachedMeasure = MeasureCache(title: title, font: font, width: measured.width, height: measured.height)
        return measured
    }

    var fittingWidth: CGFloat {
        let font = Self.font
        let space1 = Metrics.space1
        let key = FittingWidthKey(title: label.stringValue, font: font, space1: space1, scale: window?.backingScaleFactor ?? 2)
        if let cached = cachedFittingWidth, cached.key == key { return cached.width }
        let width = measuredMetrics().width + 2 * space1
        cachedFittingWidth = (key, width)
        return width
    }

    override func layout() {
        super.layout()
        let font = Self.font
        let radius = Metrics.buttonCornerRadius
        let space1 = Metrics.space1
        let title = label.stringValue
        let scale = window?.backingScaleFactor ?? 2
        if let cached = cachedLayout,
           cached.width == bounds.width, cached.height == bounds.height,
           cached.title == title, cached.font == font,
           cached.radius == radius, cached.space1 == space1, cached.scale == scale {
            return
        }
        cachedLayout = (bounds.width, bounds.height, title, font, radius, space1, scale)
        if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
        let height = measuredMetrics().height
        let frame = NSRect(x: space1, y: (bounds.height - height) / 2, width: max(0, bounds.width - 2 * space1), height: height)
        if label.frame != frame { label.frame = frame }
    }

    override func updateLayer() {
        performWithTheme {
            let background = isPressed ? Palette.pressedFill : isHovered ? Palette.hoverFill : .clear
            let ink = isHovered || isPressed ? Palette.textPrimary : Palette.textSecondary
            let key: LayerColorKey?
            if let bgKey = ColorKey(background), let inkKey = ColorKey(ink) {
                key = LayerColorKey(background: bgKey, text: inkKey)
            } else {
                key = nil
            }
            if let key, appliedLayerKey == key { return }
            let bg = background.cgColor
            if layer?.backgroundColor != bg { layer?.backgroundColor = bg }
            if label.textColor != ink { label.textColor = ink }
            appliedLayerKey = key
            onApplyLayer?()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeAlways])
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseDown(with event: NSEvent) { isPressed = true }

    override func mouseUp(with event: NSEvent) {
        isPressed = false
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onPress?()
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return onPress != nil
    }
}
