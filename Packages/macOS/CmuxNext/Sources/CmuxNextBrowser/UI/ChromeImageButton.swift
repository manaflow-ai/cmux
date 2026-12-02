import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// A Chrome bubble's image button (`views::ImageButton` with the circular ink drop: the find bar's arrows and Close,
/// the zoom bubble's - and +): the glyph in the text colour at 0xB3 (`DeriveDefaultIconColor`), a further 0x61 when
/// disabled (`kDisabledControlAlpha`), a full circle of the button under the pointer and while pressed.
final class ChromeImageButton: ClickableButton {
    private var hovering = false {
        didSet { if hovering != oldValue { applyColors() } }
    }
    private var tracking: NSTrackingArea?

    static let iconAlpha: CGFloat = CGFloat(0xB3) / 255
    static let disabledAlpha: CGFloat = CGFloat(0x61) / 255

    init(icon: IconName, style: IconStyle = .line, size: CGFloat, label: String, id: String) {
        super.init(frame: .zero)
        image = .icon(icon, size: size, style: style)
        imagePosition = .imageOnly
        isBordered = false
        wantsLayer = true
        layer?.cornerCurve = .circular
        themedToolTip = label
        setAccessibilityLabel(label)
        setAccessibilityIdentifier(id)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        layer?.cornerRadius = min(bounds.width, bounds.height) / 2 // radius-allow: Chrome's circular ink drop (Emphasis kMaximum)
    }

    override var isEnabled: Bool {
        didSet { applyColors() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    func applyColors() {
        performWithTheme {
            let material = BrowserMaterial.current
            let alpha = Self.iconAlpha * (isEnabled ? 1 : Self.disabledAlpha)
            contentTintColor = material.onSurface.nsColor.withAlphaComponent(alpha)
            let pressed = isHighlighted && isEnabled
            let fill: NSColor? = pressed ? material.toolbarInkDropRipple.nsColor
                : (hovering && isEnabled ? material.toolbarInkDropHover.nsColor : nil)
            layer?.backgroundColor = fill?.cgColor
        }
    }
}
