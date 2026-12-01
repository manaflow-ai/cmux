import AppKit

/// The material under a ``CmuxDialogView``: the sheet surface's glass with the popups' one shadow. Every cmux
/// dialog draws on it: a browser tab's JavaScript alert, confirm, prompt and Leave site? dialog, an HTTP
/// sign-in, and the app's own confirms.
///
/// The card floats in the overlay panel, a clear window over the window it covers (a Chromium page, the
/// main window). Its glass is the floating glass's gallery pick (``OverlayGlassVariant/picked``: Apple's
/// Liquid Glass, Lawrence 2026-11-09 "i need to be able to see liquid glass effect"); the blur (macOS 14
/// and 15) samples what is behind the window; Reduce Transparency keeps the opaque surface.
@MainActor
final class CmuxDialogCardSurface: NSView {
    /// The card's material: the sheet's Liquid Glass, the blur before macOS 26, opaque under Reduce Transparency.
    let glass: OverlaySurfaceView
    /// The layer that casts the card's shadow, behind the glass: shaped by the card's rounded rect and cut
    /// away under it, so it never darkens the translucent glass (``PopupHostView``'s shadow).
    let shadowLayer = CALayer()
    private let shadowCutout = CAShapeLayer()
    /// Whether a mostly opaque backing sits between the glass and the words (``CmuxDialogSpec/backsText``).
    private let backsText: Bool

    /// A card drawing `content` on its glass; `activeLook` keeps the key-window glass while the card fades out.
    /// `cornerRadius` is the card's corner: concentric with its buttons (``CmuxDialogMetrics/card``) by default.
    /// `overApps` is a prompt floating over every app (``CmuxFloatingDialogPanel``): the ``SurfaceRole/prompt``
    /// glass, the theme's tint at a veil dense enough for any app's pixels under it.
    init(content: NSView, activeLook: ActiveLookScope?, usesTransientMaterial: Bool = false, overApps: Bool = false,
         backsText: Bool = false,
         cornerRadius: CGFloat = CmuxDialogMetrics.card.outerRadius) {
        glass = overApps
            ? Glass.makeSurface(.prompt, content: content, activeLook: activeLook)
            : usesTransientMaterial
            ? Glass.makeOverlayPanel(content: content, tone: .neutralGlass(.transient), activeLook: activeLook)
            : Glass.makeSurface(.sheet, content: content, activeLook: activeLook)
        glass.cornerRadius = cornerRadius
        glass.samplesBehindWindow = true
        self.backsText = backsText
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        let elevation = PopupStyle.standard.elevation
        shadowLayer.shadowColor = NSColor.black.cgColor
        shadowLayer.shadowOpacity = Float(elevation.alpha)
        shadowLayer.shadowRadius = elevation.layerRadius
        shadowLayer.shadowOffset = elevation.layerOffset()
        shadowCutout.fillRule = .evenOdd
        shadowLayer.mask = shadowCutout
        layer?.addSublayer(shadowLayer)
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setAccessibilityElement(false)
        applyBacking()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyBacking()
    }

    /// The backing fills the glass's content layer, cut to the card's own corner, so it follows the rounded shape
    /// in both appearances.
    private func applyBacking() {
        guard backsText else { return }
        let content = glass.contentView
        content.wantsLayer = true
        guard let layer = content.layer else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(Self.backingAlpha).cgColor
        }
        layer.cornerRadius = glass.cornerRadius
        layer.cornerCurve = .continuous
        layer.masksToBounds = true
    }

    /// How dense the backing is: the glass still tints through, the text behind never does.
    static var backingAlpha: CGFloat { 0.92 }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") } // crash-allow: never decoded from a nib

    override func layout() {
        super.layout()
        placeShadow()
    }

    /// Shapes the shadow to the card's rect at the glass's corner, cut away under the card.
    private func placeShadow() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        // CoreGraphics refuses a corner wider than half the rect.
        let radius = min(glass.cornerRadius, min(bounds.width, bounds.height) / 2)
        let shape = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        let band = PopupStyle.standard.shadowMargin * 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shadowLayer.frame = bounds
        shadowLayer.shadowPath = shape
        let cutout = CGMutablePath()
        cutout.addRect(bounds.insetBy(dx: -band, dy: -band))
        cutout.addPath(shape)
        shadowCutout.frame = bounds
        shadowCutout.path = cutout
        CATransaction.commit()
    }
}
