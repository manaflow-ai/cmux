import AppKit
import CmuxNextDesign

/// A rounded card for a row in the Computer Use window and its drag panel:
/// the theme's card tint (`ThemeTokens.cardFill`, a translucent fill over
/// whatever is behind it, never opaque) and a thin light rim one device
/// pixel wide (the primary text at `CardSurfaceView.lightEdgeShare`), so the
/// card reads in light and dark. The window keeps its own backdrop; only
/// the card draws. It takes no clicks.
final class OnboardingCardView: NSView {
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

    private struct AppliedColorKey: Equatable {
        let fill: ColorKey
        let border: ColorKey
        let borderWidth: CGFloat
        let scale: CGFloat
    }

    private var loop: RenderLoop?
    private var appliedColorKey: AppliedColorKey?
    var onApplyColors: (@MainActor () -> Void)?

    init(cornerRadius: CGFloat) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.cornerRadius = cornerRadius
        setAccessibilityElement(false)
        loop = RenderLoop { [weak self] in
            _ = ThemeScope.app.store.input
            self?.applyColors()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyColors()
    }

    func applyColors() {
        let scale = max(window?.backingScaleFactor ?? 2, 1)
        let borderWidth = Metrics.lineWidth(1 / scale)
        performWithTheme {
            let fill = themeTokens.cardFill.nsColor
            let border = Palette.textPrimary.withAlphaComponent(CardSurfaceView.lightEdgeShare)
            let key: AppliedColorKey?
            if let fillKey = ColorKey(fill), let borderKey = ColorKey(border) {
                key = AppliedColorKey(fill: fillKey, border: borderKey, borderWidth: borderWidth, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedColorKey == key { return }
            layer?.backgroundColor = fill.cgColor
            layer?.borderColor = border.cgColor
            layer?.borderWidth = borderWidth
            appliedColorKey = key
            onApplyColors?()
        }
    }
}
