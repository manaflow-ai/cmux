import AppKit
import CmuxNextDesignTokens

/// The key that presses a dialog button, on a small rounded plate at the button's trailing end ("Not Now esc",
/// "Turn On ↩"; Lawrence 2026-11-09): the Linear-style hint (``CmuxDialogKeycapStyle/linearKbd``, Lawrence
/// 2026-11-16), centred on the button's height one inset from its end, its corners following the button's: its radius
/// is the button's less that inset (concentric). The Keycap Playground draws the other styles to compare. It takes no clicks: the button
/// under it does.
@MainActor
final class CmuxDialogKeycapView: NSView {
    struct MetricsKey: Equatable {
        let text: String
        let font: NSFont?
        let scale: CGFloat
    }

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

    private struct PaintKey: Equatable {
        let ink: ColorKey
        let glyph: ColorKey
        let scale: CGFloat
    }

    let label: ChromeLabel
    let style: CmuxDialogKeycapStyle
    /// The plate's corner when its owner sets it (a tooltip's, concentric with the tooltip); nil: the style's, concentric
    /// with the dialog button.
    let cornerOverride: CGFloat?
    private(set) var cachedNaturalSize: (key: MetricsKey, size: NSSize)?
    private var appliedPaintKey: PaintKey?
    var measureNaturalSize: @MainActor (ChromeLabel) -> NSSize = { $0.naturalSize }
    var onPaint: (@MainActor () -> Void)?

    init(_ glyph: String, style: CmuxDialogKeycapStyle = .linearKbd, cornerRadius: CGFloat? = nil) { // concentric-allow: the owner passes its own nested corner (a tooltip's radius less the keycap inset)
        label = ChromeLabel(labelWithString: glyph)
        self.style = style
        cornerOverride = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
        label.font = Typography.system(.default, size: style.glyphSize, weight: style.glyphWeight)
        label.alignment = .center
        addSubview(label)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") } // crash-allow: never decoded from a nib

    private func currentNaturalSize() -> NSSize {
        let key = MetricsKey(text: label.stringValue, font: label.font, scale: window?.backingScaleFactor ?? WindowlessScale.current ?? 2)
        if let cached = cachedNaturalSize, cached.key == key { return cached.size }
        let size = measureNaturalSize(label)
        cachedNaturalSize = (key, size)
        return size
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        cachedNaturalSize = nil
        needsLayout = true
    }

    /// The key's width for `height`: on a plate, the glyph and a little room each side, never narrower than square;
    /// a bare glyph, its own width.
    func width(forHeight height: CGFloat) -> CGFloat {
        let textWidth = ceil(currentNaturalSize().width)
        guard style.hasPlate else { return textWidth }
        return max(height, textWidth + style.platePadding * 2)
    }

    /// The key's height in a button `buttonHeight` tall.
    func height(inButton buttonHeight: CGFloat) -> CGFloat {
        guard style.hasPlate else { return ceil(currentNaturalSize().height) }
        return style.plateHeight ?? max(0, buttonHeight - style.trailing * 2)
    }

    /// Colors the plate (the title's ink, faint) and the glyph (the key hint's ink).
    func paint(ink: NSColor, glyph: NSColor) {
        let scale = window?.backingScaleFactor ?? WindowlessScale.current ?? 2
        let key: PaintKey?
        if let inkKey = ColorKey(ink, in: effectiveAppearance),
           let glyphKey = ColorKey(glyph, in: effectiveAppearance) {
            key = PaintKey(ink: inkKey, glyph: glyphKey, scale: scale)
        } else {
            key = nil
        }
        if let key, appliedPaintKey == key { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = style.fillAlpha > 0 ? ink.withAlphaComponent(style.fillAlpha).cgColor : nil
            layer?.borderWidth = style.borderAlpha > 0 ? 1 : 0
            layer?.borderColor = ink.withAlphaComponent(style.borderAlpha).cgColor
        }
        label.textColor = glyph.withAlphaComponent(glyph.alphaComponent * style.glyphAlpha)
        appliedPaintKey = key
        onPaint?()
    }

    // The button sets the plate's frame in its own layout, after the plate's layout pass: the corner follows the
    // size here too, so it never keeps the corner of an earlier size.
    override func setFrameSize(_ newSize: NSSize) {
        let changed = frame.size != newSize
        super.setFrameSize(newSize)
        let radius = plateCornerRadius(fitting: newSize)
        if layer?.cornerRadius != radius { layer?.cornerRadius = radius } // concentric-allow: the style's concentric corner, or the owner's nested one
        if changed { needsLayout = true }
    }

    override func layout() {
        super.layout()
        let radius = plateCornerRadius(fitting: bounds.size)
        if layer?.cornerRadius != radius { layer?.cornerRadius = radius } // concentric-allow: the style's concentric corner, or the owner's nested one
        let size = currentNaturalSize()
        label.frame = NSRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                             width: size.width, height: size.height)
    }

    /// The plate's corner at `size`: the owner's or the style's, at most half the plate's height; 0 with no plate.
    private func plateCornerRadius(fitting size: NSSize) -> CGFloat {
        guard style.hasPlate else { return 0 }
        guard let cornerOverride else { return style.keycapCornerRadius(fitting: size) }
        return max(0, min(cornerOverride, min(size.width, size.height) / 2))
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
