public import AppKit
import CmuxNextDesign

/// The omnibar's zoom pill (`140%`), shown left of the trailing icons whenever the page zoom is not 100%
/// (matching Helium's zoomed address bar). Clicking opens the compact Zoom popover anchored under the pill.
final class OmnibarZoomButton: NSView, PointerHoverReporting, GlassMenuAnchorControl {
    private let label = ChromeLabel(labelWithString: "")
    private var hover: PointerHover?
    private var isHovered: Bool { hover?.isHovering ?? false }
    var isPointerHovering: Bool { isHovered }
    var onPress: ((NSView) -> Void)?

    /// `GlassMenuAnchorControl`: keeps the pressed/hovered fill while the zoom popover is open.
    var holdsPress: Bool { false }
    var pressTracker: ((NSEvent) -> Void)?
    var isMenuOpen = false {
        didSet {
            guard isMenuOpen != oldValue else { return }
            paintFill(animated: false)
        }
    }

    private let density = DensityBinding()
    private(set) var zoomPercent = 100

    /// The text shown now (tests).
    var shownText: String { label.stringValue }

    /// Whether the pill should be shown (any non-100% zoom).
    var isZoomed: Bool { zoomPercent != 100 }

    /// The pill's height: Helium's 20 pt inside a 28 pt bar (`starPlateSize - 4`, floor 18 pt).
    private static var pillHeight: CGFloat { max(18, OmnibarStyle.starPlateSize - 4) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = Metrics.buttonCornerRadius(proportionalTo: Self.pillHeight)
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false

        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = Typography.system(.monospacedDigit, size: Typography.caption.pointSize, weight: .medium)
        label.alignment = .center
        label.setContentCompressionResistancePriority(.keepsTextWidth, for: .horizontal)
        addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            density.bind(heightAnchor.constraint(equalToConstant: 0)) { Self.pillHeight },
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityIdentifier("cmux.browser.omnibarZoom")

        hover = PointerHover(self) { [weak self] _ in self?.paintFill(animated: true) }
        density.update { [weak self] in
            self?.label.font = Typography.system(.monospacedDigit, size: Typography.caption.pointSize, weight: .medium)
            self?.needsDisplay = true
        }
        density.start()
        setZoom(1)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setZoom(_ zoom: Double) {
        let percent = BrowserZoom.percent(zoom)
        guard percent != zoomPercent || label.stringValue.isEmpty else { return }
        zoomPercent = percent
        let text = "\(percent)%"
        label.stringValue = text
        let help = Strings.toolbarZoom(percent)
        setAccessibilityLabel(help)
        setAccessibilityValue(text)
        toolTip = help
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = Metrics.buttonCornerRadius(proportionalTo: bounds.height)
    }

    /// The whole pill takes the press, and the first click in a window that is not key acts (as the star).
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        onPress?(self)
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?(self)
        return onPress != nil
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
        hover?.refresh()
        if window != nil { needsDisplay = true }
    }

    nonisolated override var wantsUpdateLayer: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateLayer() {
        if layer?.animation(forKey: "backgroundColor") == nil { paintFill(animated: false) }
        performWithTheme {
            label.textColor = OmnibarStyle.textPrimary
        }
    }

    private func paintFill(animated: Bool) {
        guard let layer else { return }
        performWithTheme {
            let fill = (isHovered || isMenuOpen) ? Palette.pressedFill : ChromeHover.raisedHoverFill
            ChromeHover.paint(layer, fill, animated: animated && window != nil)
        }
    }
}
