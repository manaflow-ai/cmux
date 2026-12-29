import AppKit
import CmuxNextDesign
import QuartzCore

/// Real colors in a palette row's icon place (R98): one color is a dot,
/// several (a theme) are side-by-side stripes in a rounded square. A
/// hairline in the separator color keeps a swatch that matches the palette
/// background visible.
final class PaletteSwatchView: NSView {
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

    private struct LayoutKey: Equatable {
        let bounds: CGRect
        let stripeCount: Int
        let tileCornerRadius: CGFloat
    }

    private struct BorderKey: Equatable {
        let color: ColorKey
        let width: CGFloat
        let scale: CGFloat
    }

    private static let noActions: [String: CAAction] = [
        "position": NSNull(), "bounds": NSNull(), "backgroundColor": NSNull(),
    ]

    var colors: [ThemeRGB] = [] {
        didSet { if colors != oldValue { rebuild() } }
    }

    private(set) var stripes: [CALayer] = []
    private var appliedLayoutKey: LayoutKey?
    private var appliedBorderKey: BorderKey?
    var onApplyLayout: (@MainActor () -> Void)?
    var onApplyBorder: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerCurve = .continuous
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func rebuild() {
        let oldCount = stripes.count
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        while stripes.count < colors.count {
            let stripe = CALayer()
            stripe.actions = Self.noActions
            layer?.addSublayer(stripe)
            stripes.append(stripe)
        }
        while stripes.count > colors.count {
            stripes.removeLast().removeFromSuperlayer()
        }
        for (stripe, color) in zip(stripes, colors) {
            let cg = color.cgColor
            if stripe.backgroundColor != cg { stripe.backgroundColor = cg }
        }
        CATransaction.commit()
        if oldCount != stripes.count {
            appliedLayoutKey = nil
            needsLayout = true
        }
    }

    override func layout() {
        super.layout()
        let tileRadius = PaletteLayout.tileCornerRadius
        let key = LayoutKey(bounds: bounds, stripeCount: stripes.count, tileCornerRadius: tileRadius)
        if appliedLayoutKey != key {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let width = bounds.width / CGFloat(max(1, stripes.count))
            for (index, stripe) in stripes.enumerated() {
                let frame = CGRect(x: CGFloat(index) * width, y: 0, width: width, height: bounds.height)
                if stripe.frame != frame { stripe.frame = frame }
            }
            let radius = colors.count == 1 ? min(bounds.width, bounds.height) / 2 : tileRadius
            if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
            CATransaction.commit()
            appliedLayoutKey = key
            onApplyLayout?()
        }
        applyBorder()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyBorder()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyBorder()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyBorder()
    }

    private func applyBorder() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let borderColor = Palette.separator
            let borderWidth = Metrics.lineWidth(Metrics.dividerThickness)
            let key = ColorKey(borderColor, in: effectiveAppearance).map {
                BorderKey(color: $0, width: borderWidth, scale: scale)
            }
            if let key, appliedBorderKey == key { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layer?.borderColor = borderColor.cgColor
            }
            if layer?.borderWidth != borderWidth { layer?.borderWidth = borderWidth }
            CATransaction.commit()
            appliedBorderKey = key
            onApplyBorder?()
        }
    }
}
