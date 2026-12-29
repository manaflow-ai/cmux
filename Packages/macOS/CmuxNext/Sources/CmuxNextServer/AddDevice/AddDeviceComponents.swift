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

    private struct ThemeKey: Equatable {
        let color: ColorKey
        let height: CGFloat
    }

    private var heightConstraint: NSLayoutConstraint?
    private var appliedThemeKey: ThemeKey?
    var onApplyTheme: (@MainActor () -> Void)?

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
        let height = addDeviceHairline(in: window)
        performWithTheme {
            let color = Palette.separator
            let key = ColorKey(color).map { ThemeKey(color: $0, height: height) }
            if let key, appliedThemeKey == key { return }
            if heightConstraint?.constant != height { heightConstraint?.constant = height }
            layer?.backgroundColor = color.cgColor
            appliedThemeKey = key
            onApplyTheme?()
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

/// Quiet translucent monospaced box holding a single-line copyable terminal command.
@MainActor
final class AddDeviceCommandWell: NSView {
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

    private struct ThemeKey: Equatable {
        let ink: ColorKey
        let background: ColorKey
        let border: ColorKey
        let cornerRadius: CGFloat
        let borderWidth: CGFloat
    }

    let field: NSTextField
    private var appliedThemeKey: ThemeKey?
    var onApplyTheme: (@MainActor () -> Void)?

    init(command: String, width: CGFloat, accessibilityID: String) {
        field = NSTextField(labelWithString: command)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerCurve = .continuous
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
        let cornerRadius = Metrics.buttonCornerRadius // radius-allow: command well matches input box corners
        let borderWidth = contrast ? 1 : addDeviceHairline(in: window)
        performWithTheme {
            let ink = Palette.sheetText(.primary)
            let background = ink.withAlphaComponent(isDark ? 0.055 : 0.035)
            let border = ink.withAlphaComponent(contrast ? 0.45 : (isDark ? 0.10 : 0.11))
            let key: ThemeKey?
            if let inkKey = ColorKey(ink),
               let bgKey = ColorKey(background),
               let borderKey = ColorKey(border) {
                key = ThemeKey(ink: inkKey, background: bgKey, border: borderKey,
                               cornerRadius: cornerRadius, borderWidth: borderWidth)
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key { return }
            field.textColor = ink
            if layer?.cornerRadius != cornerRadius { layer?.cornerRadius = cornerRadius }
            layer?.backgroundColor = background.cgColor
            if layer?.borderWidth != borderWidth { layer?.borderWidth = borderWidth }
            layer?.borderColor = border.cgColor
            appliedThemeKey = key
            onApplyTheme?()
        }
    }
}
