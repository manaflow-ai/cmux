import AppKit
import CmuxNextDesign

/// The pill a pane's top right buttons sit on in the grouped and glass styles (`appearance.toolbarButtonStyle`,
/// ``PaneToolbarView``): grouped is the hover fill as one solid pill; glass is the theme's glass tint with a hairline
/// rim. Its ends are round at any height. It takes no clicks, so every button under it stays reachable.
final class ToolbarGroupPill: NSView {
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

    private struct LayerKey: Equatable {
        let style: ToolbarButtonStyle
        let fill: ColorKey?
        let rim: ColorKey?
        let scale: CGFloat
    }

    var style: ToolbarButtonStyle = .standard {
        didSet { if style != oldValue { needsDisplay = true } }
    }
    private static let noActions: [String: any CAAction] = [
        "bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull(), "borderColor": NSNull(),
        "borderWidth": NSNull(), "cornerRadius": NSNull(), "hidden": NSNull(),
    ]
    private var appliedLayerKey: LayerKey?
    var onApplyLayer: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        // Frame and color changes snap: the pill follows the buttons, which move without animation.
        layer?.actions = Self.noActions
        isHidden = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        let radius = bounds.height / 2 // radius-allow: a pill's round ends
        if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsDisplay = true
    }

    override func updateLayer() {
        guard let layer else { return }
        let look = performWithTheme { Self.look(style) }
        let scale = window?.backingScaleFactor ?? 2
        let fillKey = look.fill.flatMap { ColorKey($0, in: effectiveAppearance) }
        let rimKey = look.rim.flatMap { ColorKey($0, in: effectiveAppearance) }
        let key: LayerKey? = if (look.fill == nil || fillKey != nil), (look.rim == nil || rimKey != nil) {
            LayerKey(style: style, fill: fillKey, rim: rimKey, scale: scale)
        } else {
            nil
        }
        if let key, appliedLayerKey == key { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer.backgroundColor = look.fill?.cgColor
            layer.borderColor = look.rim?.cgColor
            layer.borderWidth = look.rim == nil ? 0 : 1
        }
        appliedLayerKey = key
        onApplyLayer?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// The pill's fill and rim for `style`, from the active theme's tokens (run inside `performWithTheme`).
    static func look(_ style: ToolbarButtonStyle) -> (fill: NSColor?, rim: NSColor?) {
        switch style {
        case .standard, .plain: (nil, nil)
        case .grouped: (Palette.hoverFill, nil)
        case .glass: (Palette.glassTint, Palette.separator)
        }
    }
}
