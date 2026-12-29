public import AppKit

/// A quiet translucent surface input box for Settings Phase 1 neutral sheet dialogs (Add Machine,
/// Add a Device). Uses a faint primary-ink tint and a 1-device-pixel hairline border instead of an
/// opaque solid fill so inputs integrate cleanly onto neutral glass in both dark and light themes.
@MainActor
public final class CmuxDialogFieldBox: NSView {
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
        let editing: Bool
        let hovering: Bool
        let isDark: Bool
        let contrast: Bool
        let cornerRadius: CGFloat
        let borderWidth: CGFloat
        let ink: ColorKey
        let scale: CGFloat
    }

    public let field: NSTextField
    /// Called with true when the field takes keyboard focus and false when editing ends.
    public var onEditingChange: ((Bool) -> Void)?
    var editing = false {
        didSet {
            guard editing != oldValue else { return }
            applyTheme()
        }
    }
    var hovering = false {
        didSet {
            guard hovering != oldValue else { return }
            applyTheme()
        }
    }
    private var tracking: NSTrackingArea?
    private var heightConstraint: NSLayoutConstraint?
    private var appliedThemeKey: AppliedThemeKey?
    var onApplyTheme: (@MainActor () -> Void)?

    /// The box's height; updating it resizes the container cleanly.
    public var height: CGFloat {
        get { heightConstraint?.constant ?? 0 }
        set { if heightConstraint?.constant != newValue { heightConstraint?.constant = newValue } }
    }

    public init(field: NSTextField, height: CGFloat, horizontalInset: CGFloat = 11) {
        self.field = field
        super.init(frame: .zero)
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.translatesAutoresizingMaskIntoConstraints = false
        if let themed = field as? ThemedTextField {
            themed.fill = { .clear }
            themed.ink = { Palette.sheetText(.primary) }
        } else if let secure = field as? ThemedSecureTextField {
            secure.fill = { .clear }
        }
        wantsLayer = true
        layer?.cornerRadius = CmuxDialogMetrics.buttonCornerRadius
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        (field as? any ThemedTextInput)?.onEditingChange = { [weak self] editing in
            guard let self else { return }
            self.editing = editing
            onEditingChange?(editing)
        }
        let heightConstraint = heightAnchor.constraint(equalToConstant: height)
        self.heightConstraint = heightConstraint
        NSLayoutConstraint.activate([
            heightConstraint,
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: horizontalInset),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -horizontalInset),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyTheme()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Clicking anywhere inside the box padding gives the text field keyboard focus.
    public override func mouseDown(with event: NSEvent) {
        guard field.isEditable, field.isEnabled, let window else { return super.mouseDown(with: event) }
        guard field.currentEditor() == nil else { return }
        FocusRoute(.person, "click in neutral sheet field box").moveKeyboard(in: window, to: field)
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeInKeyWindow])
    }

    public override func mouseEntered(with event: NSEvent) { hovering = true }
    public override func mouseExited(with event: NSEvent) { hovering = false }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyTheme()
    }

    func applyTheme() {
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let cornerRadius = CmuxDialogMetrics.buttonCornerRadius
        let isEditing = editing
        let isHovering = hovering
        let borderWidth: CGFloat = isEditing ? (contrast ? 2 : 1.25) : (contrast ? 1 : CmuxDialogMetrics.hairline(in: window))
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let isDark = (ThemeContext.active ?? ThemeScope.app.tokens).isDark
            let ink = Palette.sheetText(.primary)
            let key = ColorKey(ink).map {
                AppliedThemeKey(
                    editing: isEditing,
                    hovering: isHovering,
                    isDark: isDark,
                    contrast: contrast,
                    cornerRadius: cornerRadius,
                    borderWidth: borderWidth,
                    ink: $0,
                    scale: scale
                )
            }
            if let key, appliedThemeKey == key { return }
            let fillAlpha: CGFloat = isEditing
                ? (isDark ? 0.085 : 0.055)
                : isHovering
                ? (isDark ? 0.075 : 0.05)
                : (isDark ? 0.055 : 0.035)
            let borderAlpha: CGFloat = isEditing
                ? (contrast ? 0.55 : 0.36)
                : (contrast ? 0.45 : (isDark ? 0.10 : 0.11))
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if layer?.cornerRadius != cornerRadius { layer?.cornerRadius = CmuxDialogMetrics.buttonCornerRadius }
            layer?.backgroundColor = ink.withAlphaComponent(fillAlpha).cgColor
            layer?.borderColor = ink.withAlphaComponent(borderAlpha).cgColor
            layer?.borderWidth = borderWidth
            CATransaction.commit()
            appliedThemeKey = key
            onApplyTheme?()
        }
    }
}
