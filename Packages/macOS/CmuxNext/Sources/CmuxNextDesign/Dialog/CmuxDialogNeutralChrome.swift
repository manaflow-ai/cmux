import AppKit

/// A 1-device-pixel hairline divider inside a neutral sheet dialog.
@MainActor
final class CmuxDialogHairline: NSView {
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

    private struct AppliedThemeKey: Equatable {
        let hairline: CGFloat
        let separator: ColorKey
    }

    private var heightConstraint: NSLayoutConstraint?
    private var appliedThemeKey: AppliedThemeKey?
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
        let hairline = CmuxDialogMetrics.hairline(in: window)
        if let heightConstraint, heightConstraint.constant != hairline { heightConstraint.constant = hairline }
        performWithTheme {
            let separator = Palette.separator
            let key = ColorKey(separator).map { AppliedThemeKey(hairline: hairline, separator: $0) }
            if let key, appliedThemeKey == key, layer?.backgroundColor != nil { return }
            layer?.backgroundColor = separator.cgColor
            appliedThemeKey = key
            onApplyTheme?()
        }
    }
}

/// A quiet grouped surface card for a neutral sheet dialog (such as the enrollment step ledger).
@MainActor
final class CmuxDialogGroupBox: NSView {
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

    private struct AppliedThemeKey: Equatable {
        let isDark: Bool
        let contrast: Bool
        let hairline: CGFloat
        let ink: ColorKey
        let separator: ColorKey
    }

    private var appliedThemeKey: AppliedThemeKey?
    var onApplyTheme: (@MainActor () -> Void)?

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
        let hairline = CmuxDialogMetrics.hairline(in: window)
        performWithTheme {
            let isDark = (ThemeContext.active ?? ThemeScope.app.tokens).isDark
            let ink = Palette.sheetText(.primary)
            let separator = Palette.separator
            let key: AppliedThemeKey?
            if let inkKey = ColorKey(ink), let separatorKey = ColorKey(separator) {
                key = AppliedThemeKey(isDark: isDark, contrast: contrast, hairline: hairline,
                                      ink: inkKey, separator: separatorKey)
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key, layer?.backgroundColor != nil { return }
            layer?.cornerRadius = Metrics.insetCornerRadius // radius-allow: grouped surface container, not a button
            layer?.cornerCurve = .continuous
            layer?.backgroundColor = ink.withAlphaComponent(isDark ? 0.03 : 0.022).cgColor
            layer?.borderWidth = contrast ? 1 : hairline
            layer?.borderColor = contrast ? ink.withAlphaComponent(0.4).cgColor : separator.cgColor
            appliedThemeKey = key
            onApplyTheme?()
        }
    }
}

/// Quiet 28x28 close button in the top-trailing corner of a neutral sheet dialog header.
@MainActor
final class CmuxDialogHeaderCloseButton: ClickableButton {
    private static let closeSymbol: NSImage? = {
        let config = NSImage.SymbolConfiguration(pointSize: TypeScale.Base.detail, weight: TypeScale.emphasis)
        return NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?.withSymbolConfiguration(config)
    }()

    struct LayerState: Equatable {
        let cornerRadius: CGFloat
        let backgroundColor: CGColor
        let tintColor: CGColor
    }
    private var hovering = false { didSet { if hovering != oldValue { applyTheme() } } }
    private var tracking: NSTrackingArea?
    private(set) var appliedLayerState: LayerState?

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
        let radius = Metrics.buttonCornerRadius
        performWithTheme {
            let bg = (isHighlighted ? Palette.pressedFill : hovering ? Palette.hoverFill : .clear).cgColor
            let tint = hovering || isHighlighted ? Palette.sheetText(.primary) : Palette.sheetText(.secondary)
            let state = LayerState(cornerRadius: radius, backgroundColor: bg, tintColor: tint.cgColor)
            guard appliedLayerState != state else { return }
            appliedLayerState = state
            if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
            if layer?.cornerCurve != .continuous { layer?.cornerCurve = .continuous }
            if layer?.backgroundColor != bg { layer?.backgroundColor = bg }
            if contentTintColor != tint { contentTintColor = tint }
        }
    }
}
