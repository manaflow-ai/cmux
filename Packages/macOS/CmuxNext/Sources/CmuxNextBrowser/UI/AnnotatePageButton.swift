public import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// The Annotate Page button, left of the bookmark star in the omnibar (Lucas, 2026-12-04: "this mouse button on the
/// left of the bookmark/star to allow people to enter the annotate page"). The star's plate, size and hover; a press
/// runs `toggleBrowserDesignMode`, as the toolbar's Annotate Page button does. While Annotate Page is on, the pointer
/// draws in the pick's blue on the plate.
final class AnnotatePageButton: NSView, PointerHoverReporting {
    private let image = InkCenteredGlyphView()
    private var hover: PointerHover?
    private var isHovered: Bool { hover?.isHovering ?? false }
    var isPointerHovering: Bool { isHovered }
    var onPress: (() -> Void)?

    /// Whether Annotate Page is on for the tab on screen.
    var isOn = false {
        didSet {
            guard isOn != oldValue else { return }
            setAccessibilityValue(isOn ? "1" : "0")
            applyTint()
            needsDisplay = true
        }
    }

    struct LayoutKey: Equatable {
        let boundsSize: NSSize
        let cornerRadius: CGFloat
    }
    private static let pickColor = NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 1) // colour-allow: Annotate Page's pick blue
    private let density = DensityBinding()
    private(set) var cachedGlyph: (side: CGFloat, image: NSImage)?
    private(set) var cachedLayoutKey: LayoutKey?
    private(set) var appliedTintColor: CGColor?
    private(set) var appliedFillColor: CGColor??

    /// The pointer's ink over its drawing side, measured in the app at 2x (2026-12-05): 16 pt of ink beside a star
    /// of 15 pt, at 0.83 of the star's side.
    static let inkRatio: CGFloat = 17.5 / 24
    /// The pointer's share of the star's drawing side. Drawn at the star's side the pointer stood about 2 px taller
    /// than the star beside it (Lucas 2026-12-05: "make this click icon a bit smaller"): the star's ink is
    /// `OmnibarMetrics.starInkRatio` of its side. At this share the two inks are one height.
    static let sideShare: CGFloat = OmnibarMetrics.starInkRatio / inkRatio

    /// The pointer's drawing side for a star of `star`, on half points.
    static func side(star: CGFloat) -> CGFloat { (star * sideShare * 2).rounded() / 2 }

    private func applyImage(star: CGFloat = OmnibarStyle.starIconSize) {
        let side = OmnibarStyle.annotateIconSize ?? Self.side(star: star)
        let glyph: NSImage
        if let cached = cachedGlyph, cached.side == side {
            glyph = cached.image
        } else {
            // chrome-icons: allow cmux Annotate Page pointer (Chrome has no such control)
            glyph = NSImage.icon(.computeruseClick, size: side)
            cachedGlyph = (side, glyph)
        }
        if image.glyph !== glyph { image.glyph = glyph }
    }

    /// From the pointer's plate to the star's in the bar's stack: Chrome's 2 pt between two location bar buttons,
    /// half the stack's own spacing (Lucas 2026-12-05: "make the icons closer together"). The two plates never
    /// overlap: both can show at once, the pointer's while Annotate Page is on and the star's under the pointer
    /// ("they are literally inside each other").
    static let starSpacing: CGFloat = 2
    /// The room after `view` in the stack `stack` of the bar's trailing buttons.
    static func spacing(after view: NSView, in stack: NSStackView) -> CGFloat {
        (view is AnnotatePageButton || view is CloudEgressButton) ? starSpacing : stack.spacing
    }
    private func applySpacing() {
        guard let stack = superview as? NSStackView, stack.arrangedSubviews.contains(self) else { return }
        stack.setCustomSpacing(Self.starSpacing, after: self)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = OmnibarStyle.starPlateCornerRadius(side: OmnibarStyle.starPlateSize)
        layer?.cornerCurve = .circular
        translatesAutoresizingMaskIntoConstraints = false
        image.autoresizingMask = [.width, .height]
        addSubview(image)
        NSLayoutConstraint.activate([
            density.bind(widthAnchor.constraint(equalToConstant: 0)) { OmnibarStyle.starPlateSize },
            density.bind(heightAnchor.constraint(equalToConstant: 0)) { OmnibarStyle.starPlateSize },
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(Strings.toolbarDesignMode)
        setAccessibilityIdentifier("cmux.browser.annotatePage")
        toolTip = Strings.toolbarDesignMode
        hover = PointerHover(self) { [weak self] _ in self?.paintFill(animated: true) }
        density.update { [weak self] in
            self?.applyImage(star: OmnibarStyle.starIconSize)
            self?.applySpacing()
            self?.applyTint()
            self?.needsDisplay = true
        }
        applyTint()
        density.start()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        let radius = OmnibarStyle.starPlateCornerRadius(side: min(bounds.width, bounds.height))
        let key = LayoutKey(boundsSize: bounds.size, cornerRadius: radius)
        guard cachedLayoutKey != key else { return }
        cachedLayoutKey = key
        if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
        if image.frame != bounds { image.frame = bounds }
    }

    /// The whole plate takes the press, and the first click in a window that is not key acts (as the star).
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }

    override func mouseDown(with event: NSEvent) {
        onPress?()
    }

    /// No cursor rect of its own: the bar's arrow shows over it (`OmnibarPointer`).
    override func resetCursorRects() {}

    override func viewDidHide() {
        super.viewDidHide()
        hover?.refresh()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        hover?.refresh()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applySpacing()
        hover?.refresh()
        applyTint()
        if window != nil { needsDisplay = true }
    }

    /// The pointer's tint now (tests).
    var shownTint: NSColor? { image.contentTintColor }

    nonisolated override var wantsUpdateLayer: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTint()
        needsDisplay = true
    }

    /// Re-reads the bar's ink (a look change: glass, transparency; `AddressBarView.repaintInk`).
    func repaintInk() { applyTint(); needsDisplay = true }

    private func applyTint() {
        performWithTheme {
            // The pick's blue, the same rgb(10, 132, 255) as Annotate Page's outlines and pen.
            let nextTint = isOn ? Self.pickColor : OmnibarStyle.inBarIconInk(for: self)
            let tintCG = nextTint.cgColor
            guard appliedTintColor != tintCG else { return }
            appliedTintColor = tintCG
            image.contentTintColor = nextTint
        }
    }

    override func updateLayer() {
        if layer?.animation(forKey: "backgroundColor") == nil { paintFill(animated: false) }
    }

    /// On: the star's hover plate stays. Off: the hover plate eases in and clears at once (`ChromeHover.fade`).
    private func paintFill(animated: Bool) {
        guard let layer else { return }
        performWithTheme {
            let fill = isHovered || isOn ? OmnibarStyle.starHoverFill(isDark: themeScope.tokens.isDark) : nil
            let fillCG = fill?.cgColor
            if appliedFillColor == .some(fillCG), layer.backgroundColor == fillCG { return }
            appliedFillColor = .some(fillCG)
            ChromeHover.paint(layer, fill, animated: animated && window != nil)
        }
    }
}
