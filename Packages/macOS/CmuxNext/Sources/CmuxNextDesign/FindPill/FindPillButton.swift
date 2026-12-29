import AppKit
import CmuxNextDesignTokens

/// A find pill's round button: borderless, ``FindPillMetrics/buttonSize`` square, with a
/// circular hover fill (and the accent tint while a toggle is on), the way Safari's find
/// buttons look on macOS 26.
final class FindPillButton: ClickableButton {
    private var hovering = false {
        didSet { if hovering != oldValue { applyColors() } }
    }
    private var tracking: NSTrackingArea?
    private(set) var cachedAttributedTitle: (title: String, font: NSFont, ink: NSColor, attributed: NSAttributedString)?

    init(image: NSImage?, title: String = "", toggle: Bool = false, target: AnyObject?, action: Selector) {
        super.init(frame: .zero)
        self.image = image
        self.title = title
        self.target = target
        self.action = action
        imagePosition = image == nil ? .noImage : .imageOnly
        if toggle { setButtonType(.pushOnPushOff) }
        isBordered = false
        wantsLayer = true
        // radius-allow: concentric with the capsule find pill (pill radius less the inset is half the button)
        layer?.cornerRadius = FindPillMetrics.buttonSize / 2 // radius-allow: concentric in the capsule pill
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: FindPillMetrics.buttonSize),
            widthAnchor.constraint(greaterThanOrEqualToConstant: FindPillMetrics.buttonSize),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var state: NSControl.StateValue {
        didSet { applyColors() }
    }

    override var isEnabled: Bool {
        didSet { applyColors() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeInActiveApp])
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    /// Re-reads the theme's inks: secondary at rest, primary under the pointer, the lit glyph while on.
    func applyColors() {
        performWithTheme {
            let on = state == .on
            let ink = on ? Palette.litGlyph : (hovering && isEnabled ? Palette.textPrimary : Palette.textSecondary)
            contentTintColor = ink
            if !title.isEmpty {
                let font = Typography.system(.default, size: TypeScale.caption, weight: .semibold)
                if let cached = cachedAttributedTitle, cached.title == title, cached.font == font, cached.ink == ink {
                    attributedTitle = cached.attributed
                } else {
                    let built = NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: ink])
                    cachedAttributedTitle = (title, font, ink, built)
                    attributedTitle = built
                }
            }
            let fill: NSColor = on ? Palette.accent.withAlphaComponent(0.2) : (hovering && isEnabled && DesignSettings.shared.showsHoverFills ? Palette.hoverFill : .clear)
            layer?.backgroundColor = fill.cgColor
            alphaValue = isEnabled ? 1 : 0.4
        }
    }

    override var intrinsicContentSize: NSSize {
        let size = super.intrinsicContentSize
        let width = title.isEmpty ? FindPillMetrics.buttonSize : max(FindPillMetrics.buttonSize, size.width + 12)
        return NSSize(width: width, height: FindPillMetrics.buttonSize)
    }
}
