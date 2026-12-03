import AppKit
import CmuxNextDesign

/// The ground of Chrome 156's toasts and bubbles in a browser pane (the find bar, the zoom bubble): an opaque
/// rounded rect in a Chrome colour with the Views elevation shadow under it.
///
/// The shadow is `gfx::ShadowValue::MakeMdShadowValues(elevation)` (ui/gfx/shadow_value.cc), the one a
/// `BubbleBorder` with `STANDARD_SHADOW` draws: a key shadow at (0, e) with blur 2e at alpha 0x3D and an ambient
/// shadow at (0, 0) with blur e at alpha 0x1F, both over `kColorShadowBase` (Google Grey 800 in light, black in
/// dark). A Views blur of b is a layer shadow radius of b / 2. Measured on Chrome 156 (lane R, B-findbar): the page
/// right under the find bar's bottom edge is 20 % darker, as this pair draws it.
///
/// The view draws behind its siblings and takes no clicks.
final class ChromeBubbleSurfaceView: NSView {
    /// The ground's corners (all four).
    var cornerRadius: CGFloat = 8 { // radius-allow: Chrome's kSmall bubble corner; owners set their own
        didSet { if cornerRadius != oldValue { needsLayout = true } }
    }
    /// The Views elevation of the shadow (8 for the find bar: `kHigh` emphasis).
    var elevation: CGFloat = 8 {
        didSet { if elevation != oldValue { applyColors(); needsLayout = true } }
    }
    /// The ground's colour, read inside the view's theme scope (theme-scoped).
    var fill: () -> NSColor = { BrowserMaterial.current.surface.nsColor } {
        didSet { applyColors() }
    }

    private let ambient = CALayer()
    private let key = CALayer()
    private let ground = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        for shadow in [ambient, key] {
            shadow.backgroundColor = nil
            shadow.shadowOffset = .zero
            layer?.addSublayer(shadow)
        }
        layer?.addSublayer(ground)
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let path = CGPath(roundedRect: bounds, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        for sublayer in [ambient, key, ground] { sublayer.frame = bounds }
        ground.cornerRadius = cornerRadius // radius-allow: the bubble's own corner, not a button
        ground.cornerCurve = .circular
        ambient.shadowPath = path
        key.shadowPath = path
        // Layer space is y-up: a negative offset falls below the ground, as Views' (0, e).
        ambient.shadowRadius = elevation / 2
        key.shadowRadius = elevation
        key.shadowOffset = CGSize(width: 0, height: -elevation)
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    /// Re-reads the ground and the shadow base from the view's theme scope.
    func applyColors() {
        performWithTheme {
            let material = BrowserMaterial.current
            // kColorShadowBase: the results shadow ids carry it at their own alpha; the bubble takes its own alphas.
            let base = material.resultsShadowKey.rgb.withAlpha(1).nsColor.cgColor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ground.backgroundColor = fill().cgColor
            ambient.shadowColor = base
            ambient.shadowOpacity = Float(0x1F) / 255
            key.shadowColor = base
            key.shadowOpacity = Float(0x3D) / 255
            CATransaction.commit()
        }
    }
}
