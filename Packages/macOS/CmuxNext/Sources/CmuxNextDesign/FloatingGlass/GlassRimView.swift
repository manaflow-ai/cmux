public import AppKit

/// The specular rim of a ``FloatingGlassStyle`` surface: a 1 px inside stroke that fades from a
/// bright top edge to a faint bottom one, drawn above the material and the content. It takes no
/// clicks.
@MainActor
public final class GlassRimView: NSView {
    private struct ColorsKey: Equatable {
        let top: FloatingGlassLook.Gray
        let bottom: FloatingGlassLook.Gray
    }

    let gradient = CAGradientLayer()
    private let stroke = CAShapeLayer()
    private(set) var cachedLayoutKey: (size: CGSize, width: CGFloat, lineWidth: CGFloat, radius: CGFloat, fadeDepth: CGFloat?)?
    private var appliedColorsKey: ColorsKey?
    var layoutApplyCount = 0
    var colorsApplyCount = 0

    /// The continuous corner radius of the surface it outlines.
    public var cornerRadius: CGFloat {
        didSet { if cornerRadius != oldValue { needsLayout = true } }
    }

    /// The rim's colors.
    public var look: FloatingGlassLook {
        didSet { if look != oldValue { applyColors() } }
    }

    /// When set, the rim fades out this far below the surface's top edge, so a tall surface (a sidebar group's block)
    /// keeps its lit top and corners and draws no hairline down its sides. Nil fades top to bottom over the whole height.
    public var fadeDepth: CGFloat? {
        didSet { if fadeDepth != oldValue { applyColors(); needsLayout = true } }
    }

    /// - Parameters:
    ///   - cornerRadius: The surface's corner radius.
    ///   - look: The rim colors for the current appearance.
    public init(cornerRadius: CGFloat, look: FloatingGlassLook) {
        self.cornerRadius = cornerRadius
        self.look = look
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(gradient)
        gradient.startPoint = CGPoint(x: 0.5, y: 1)
        gradient.endPoint = CGPoint(x: 0.5, y: 0)
        gradient.actions = ["bounds": NSNull(), "position": NSNull(), "colors": NSNull(), "locations": NSNull()]
        stroke.fillColor = nil
        stroke.strokeColor = NSColor.black.cgColor
        stroke.actions = ["bounds": NSNull(), "position": NSNull(), "path": NSNull(), "lineWidth": NSNull()]
        gradient.mask = stroke
        setAccessibilityElement(false)
        applyColors()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    public override func layout() {
        super.layout()
        let scale = max(window?.backingScaleFactor ?? 2, 1)
        let width = 1 / scale
        let lineWidth = Borders.width(width)
        let inset = bounds.insetBy(dx: width / 2, dy: width / 2)
        // CoreGraphics refuses a corner wider than half the rect.
        let radius = min(max(cornerRadius - width / 2, 0), max(min(inset.width, inset.height) / 2, 0))
        if let cached = cachedLayoutKey,
           cached.size == bounds.size,
           cached.width == width,
           cached.lineWidth == lineWidth,
           cached.radius == radius,
           cached.fadeDepth == fadeDepth,
           gradient.frame == bounds {
            return
        }
        cachedLayoutKey = (bounds.size, width, lineWidth, radius, fadeDepth)
        layoutApplyCount += 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = bounds
        stroke.frame = bounds
        // A hairline like any other: none under `appearance.borders` none (the Blocks window style).
        stroke.lineWidth = lineWidth
        stroke.path = inset.width > 0 && inset.height > 0
            ? CGPath(roundedRect: inset, cornerWidth: radius, cornerHeight: radius, transform: nil) : nil
        gradient.locations = fadeDepth.map { [0, NSNumber(value: Double(min(1, $0 / max(bounds.height, 1))))] }
        CATransaction.commit()
    }

    private func applyColors() {
        let bottom = fadeDepth == nil ? look.rimBottom : FloatingGlassLook.Gray(white: look.rimTop.white, alpha: 0)
        let key = ColorsKey(top: look.rimTop, bottom: bottom)
        guard appliedColorsKey != key else { return }
        appliedColorsKey = key
        colorsApplyCount += 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.colors = [look.rimTop.nsColor.cgColor, bottom.nsColor.cgColor]
        CATransaction.commit()
    }
}
