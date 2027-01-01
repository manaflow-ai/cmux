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

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct BorderKey: Equatable {
        let separator: ColorKey
        let borderWidth: CGFloat
    }

    private struct LayoutKey: Equatable {
        let size: CGSize
        let count: Int
        let cornerRadius: CGFloat
    }

    var colors: [ThemeRGB] = [] {
        didSet { if colors != oldValue { rebuild() } }
    }

    private var stripes: [CALayer] = []
    private var appliedBorderKey: BorderKey?
    private var appliedLayoutKey: LayoutKey?
    var stripeLayerCount: Int { stripes.count }
    var onRebuildStripes: (@MainActor () -> Void)?
    var onApplyBorder: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?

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
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        while stripes.count < colors.count {
            let stripe = CALayer()
            stripe.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
            layer?.addSublayer(stripe)
            stripes.append(stripe)
        }
        for (index, stripe) in stripes.enumerated() {
            if index < colors.count {
                if stripe.isHidden { stripe.isHidden = false }
                stripe.backgroundColor = colors[index].cgColor
            } else if !stripe.isHidden {
                stripe.isHidden = true
            }
        }
        CATransaction.commit()
        appliedLayoutKey = nil
        onRebuildStripes?()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let count = colors.count
        let cornerRadius = count == 1 ? min(bounds.width, bounds.height) / 2 : PaletteLayout.tileCornerRadius
        let key = LayoutKey(size: bounds.size, count: count, cornerRadius: cornerRadius)
        if appliedLayoutKey != key {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let width = bounds.width / CGFloat(max(1, count))
            for index in 0..<count {
                let frame = CGRect(x: CGFloat(index) * width, y: 0, width: width, height: bounds.height)
                if stripes[index].frame != frame { stripes[index].frame = frame }
            }
            if layer?.cornerRadius != cornerRadius { layer?.cornerRadius = cornerRadius }
            CATransaction.commit()
            appliedLayoutKey = key
            onLayoutPass?()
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

    private func applyBorder() {
        performWithTheme {
            let separator = Palette.separator
            let borderWidth = Metrics.lineWidth(Metrics.dividerThickness)
            let key = ColorKey(separator).map { BorderKey(separator: $0, borderWidth: borderWidth) }
            if let key, appliedBorderKey == key { return }
            layer?.borderColor = separator.cgColor
            if layer?.borderWidth != borderWidth { layer?.borderWidth = borderWidth }
            appliedBorderKey = key
            onApplyBorder?()
        }
    }
}
