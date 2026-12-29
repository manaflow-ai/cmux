import AppKit

/// A 1-device-pixel hairline divider inside a neutral sheet dialog.
@MainActor
final class CmuxDialogHairline: NSView {
    private var heightConstraint: NSLayoutConstraint?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
        let height = heightAnchor.constraint(equalToConstant: 1)
        height.isActive = true
        heightConstraint = height
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyTheme()
    }

    private func applyTheme() {
        let hairline = CmuxDialogMetrics.hairline(in: window)
        if let heightConstraint, heightConstraint.constant != hairline { heightConstraint.constant = hairline }
        performWithTheme {
            layer?.backgroundColor = Palette.separator.cgColor
        }
    }
}

/// A quiet grouped surface card for a neutral sheet dialog (such as the enrollment step ledger).
@MainActor
final class CmuxDialogGroupBox: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyTheme()
    }

    private func applyTheme() {
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        performWithTheme {
            let isDark = (ThemeContext.active ?? ThemeScope.app.tokens).isDark
            let ink = Palette.sheetText(.primary)
            layer?.cornerRadius = Metrics.insetCornerRadius // radius-allow: grouped surface container, not a button
            layer?.cornerCurve = .continuous
            layer?.backgroundColor = ink.withAlphaComponent(isDark ? 0.03 : 0.022).cgColor
            layer?.borderWidth = contrast ? 1 : CmuxDialogMetrics.hairline(in: window)
            layer?.borderColor = contrast ? ink.withAlphaComponent(0.4).cgColor : Palette.separator.cgColor
        }
    }
}

/// Quiet 28x28 close button in the top-trailing corner of a neutral sheet dialog header.
@MainActor
final class CmuxDialogHeaderCloseButton: ClickableButton {
    private static let closeSymbol: NSImage? = {
        let config = NSImage.SymbolConfiguration(pointSize: TypeScale.Base.detail, weight: TypeScale.emphasis)
        return NSImage(systemSymbolName: "xmark", accessibilityDescription: CmuxDialogStrings.cancel)?.withSymbolConfiguration(config)
    }()

    private var hovering = false { didSet { if hovering != oldValue { applyTheme() } } }
    private var tracking: NSTrackingArea?

    init(target: AnyObject?, action: Selector) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .none
        wantsLayer = true
        title = ""
        image = Self.closeSymbol
        imagePosition = .imageOnly
        self.target = target
        self.action = action
        setAccessibilityLabel(CmuxDialogStrings.cancel)
        identifier = NSUserInterfaceItemIdentifier("cmux.dialog.close")
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 28),
            heightAnchor.constraint(equalToConstant: 28),
        ])
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isHighlighted: Bool { didSet { if isHighlighted != oldValue { applyTheme() } } }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeInKeyWindow])
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    private func applyTheme() {
        performWithTheme {
            layer?.cornerRadius = Metrics.buttonCornerRadius
            layer?.cornerCurve = .continuous
            layer?.backgroundColor = (isHighlighted ? Palette.pressedFill : hovering ? Palette.hoverFill : .clear).cgColor
            contentTintColor = hovering || isHighlighted ? Palette.sheetText(.primary) : Palette.sheetText(.secondary)
        }
    }
}
