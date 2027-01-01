public import AppKit

/// ``OverlaySurfaceView/edgeView``: a one-device-pixel inside stroke of the theme's edge color along the
/// surface's continuous rounded rect, above the material and the content. It takes no clicks.
@MainActor
public final class ThemeEdgeView: NSView {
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

    private let stroke = CAShapeLayer()
    private(set) var cachedLayoutKey: (size: CGSize, width: CGFloat, lineWidth: CGFloat, radius: CGFloat)?
    private var appliedStrokeColorKey: ColorKey?
    var onApplyStrokeColor: (@MainActor () -> Void)?

    /// The continuous corner radius of the surface it outlines.
    public var cornerRadius: CGFloat {
        didSet { if cornerRadius != oldValue { needsLayout = true } }
    }

    /// The edge's color: the theme's (``OverlaySurfaceView/themeEdge(_:)``), clear under `appearance.borders` none.
    public var color: NSColor = .clear {
        didSet { applyStrokeColor() }
    }

    private func applyStrokeColor() {
        let effectiveColor = Borders.color(color)
        let key = ColorKey(effectiveColor)
        if let key, appliedStrokeColorKey == key, stroke.strokeColor != nil { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stroke.strokeColor = effectiveColor.cgColor
        CATransaction.commit()
        appliedStrokeColorKey = key
        onApplyStrokeColor?()
    }

    init(cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
        stroke.fillColor = nil
        stroke.strokeColor = nil
        stroke.actions = ["bounds": NSNull(), "position": NSNull(), "path": NSNull(), "lineWidth": NSNull(), "strokeColor": NSNull()]
        layer?.addSublayer(stroke)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStrokeColor()
    }

    public override func layout() {
        super.layout()
        let width = 1 / max(window?.backingScaleFactor ?? 2, 1)
        let lineWidth = Borders.width(width)
        let inset = bounds.insetBy(dx: width / 2, dy: width / 2)
        let radius = min(max(cornerRadius - width / 2, 0), max(min(inset.width, inset.height) / 2, 0))
        if let cached = cachedLayoutKey,
           cached.size == bounds.size,
           cached.width == width,
           cached.lineWidth == lineWidth,
           cached.radius == radius,
           stroke.frame == bounds {
            return
        }
        cachedLayoutKey = (bounds.size, width, lineWidth, radius)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stroke.frame = bounds
        stroke.lineWidth = lineWidth
        stroke.path = inset.width > 0 && inset.height > 0
            ? CGPath(roundedRect: inset, cornerWidth: radius, cornerHeight: radius, transform: nil) : nil
        CATransaction.commit()
    }
}
