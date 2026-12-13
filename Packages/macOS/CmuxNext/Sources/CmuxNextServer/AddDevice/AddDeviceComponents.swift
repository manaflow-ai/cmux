public import AppKit
import CmuxNextDesign

/// One device pixel in `window` (1 pt on a 1x display).
@MainActor
func addDeviceHairline(in window: NSWindow?) -> CGFloat {
    1 / max(window?.backingScaleFactor ?? 2, 1)
}

/// theme-scoped
@MainActor
func addDeviceSheetInk(_ ink: ThemeInk) -> NSColor {
    Palette.sheetText(ink)
}

/// theme-scoped
@MainActor
func addDeviceDangerInk() -> NSColor {
    Palette.danger
}

/// theme-scoped
@MainActor
func addDeviceSuccessInk() -> NSColor {
    Palette.success
}

/// theme-scoped
@MainActor
func addDeviceAttentionInk() -> NSColor {
    Palette.attention
}

/// A 1-device-pixel hairline divider inside the Add a Device sheet.
@MainActor
final class AddDeviceHairline: NSView {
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
        heightConstraint?.constant = addDeviceHairline(in: window)
        performWithTheme {
            layer?.backgroundColor = Palette.separator.cgColor
        }
    }
}

/// Quiet icon-only button for the Add a Device header (Back chevron and Close x).
@MainActor
final class AddDeviceIconButton: ClickableButton {
    private var hovering = false { didSet { if hovering != oldValue { applyTheme() } } }
    private var tracking: NSTrackingArea?

    init(symbol: String, accessibilityLabel: String, accessibilityID: String, side: CGFloat = 28,
         target: AnyObject?, action: Selector) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .none
        wantsLayer = true
        title = ""
        let config = NSImage.SymbolConfiguration(pointSize: TypeScale.Base.detail, weight: TypeScale.emphasis)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: accessibilityLabel)?.withSymbolConfiguration(config)
        imagePosition = .imageOnly
        self.target = target
        self.action = action
        setAccessibilityLabel(accessibilityLabel)
        setAccessibilityIdentifier(accessibilityID)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: side),
            heightAnchor.constraint(equalToConstant: side),
        ])
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isHighlighted: Bool { didSet { applyTheme() } }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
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

/// Quiet translucent monospaced box holding a single-line copyable terminal command.
@MainActor
final class AddDeviceCommandWell: NSView {
    let field: NSTextField

    init(command: String, width: CGFloat, accessibilityID: String) {
        field = NSTextField(labelWithString: command)
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        field.isEditable = false
        field.isSelectable = true
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.font = Typography.cardMonospaced(TypeScale.Base.detail)
        field.translatesAutoresizingMaskIntoConstraints = false
        field.setAccessibilityIdentifier(accessibilityID)
        field.themedToolTip = command

        addSubview(field)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            field.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            field.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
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
        let isDark = themeTokens.isDark
        performWithTheme {
            let ink = Palette.sheetText(.primary)
            field.textColor = ink
            layer?.cornerRadius = Metrics.buttonCornerRadius // radius-allow: command well matches input box corners
            layer?.cornerCurve = .continuous
            layer?.backgroundColor = ink.withAlphaComponent(isDark ? 0.055 : 0.035).cgColor
            layer?.borderWidth = contrast ? 1 : addDeviceHairline(in: window)
            layer?.borderColor = ink.withAlphaComponent(contrast ? 0.45 : (isDark ? 0.10 : 0.11)).cgColor
        }
    }
}
