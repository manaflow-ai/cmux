public import AppKit

/// A quiet translucent surface input box for Settings Phase 1 neutral sheet dialogs (Add Machine,
/// Add a Device). Uses a faint primary-ink tint and a 1-device-pixel hairline border instead of an
/// opaque solid fill so inputs integrate cleanly onto neutral glass in both dark and light themes.
@MainActor
public final class CmuxDialogFieldBox: NSView {
    public let field: NSTextField
    /// Called with true when the field takes keyboard focus and false when editing ends.
    public var onEditingChange: ((Bool) -> Void)?
    private var editing = false
    private var hovering = false
    private var tracking: NSTrackingArea?
    private var contrastObserver: (any NSObjectProtocol)?
    private var heightConstraint: NSLayoutConstraint?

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
            applyTheme()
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
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    public override func mouseEntered(with event: NSEvent) {
        hovering = true
        applyTheme()
    }

    public override func mouseExited(with event: NSEvent) {
        hovering = false
        applyTheme()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let contrastObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(contrastObserver)
            self.contrastObserver = nil
        }
        if window != nil {
            contrastObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.applyTheme() }
            }
        }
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

    private func applyTheme() {
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        performWithTheme {
            let isDark = (ThemeContext.active ?? ThemeScope.app.tokens).isDark
            let ink = Palette.sheetText(.primary)
            let fillAlpha: CGFloat = editing
                ? (isDark ? 0.085 : 0.055)
                : hovering
                ? (isDark ? 0.075 : 0.05)
                : (isDark ? 0.055 : 0.035)
            let borderAlpha: CGFloat = editing
                ? (contrast ? 0.55 : 0.36)
                : (contrast ? 0.45 : (isDark ? 0.10 : 0.11))
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.cornerRadius = CmuxDialogMetrics.buttonCornerRadius
            layer?.backgroundColor = ink.withAlphaComponent(fillAlpha).cgColor
            layer?.borderColor = ink.withAlphaComponent(borderAlpha).cgColor
            layer?.borderWidth = editing ? (contrast ? 2 : 1.25) : (contrast ? 1 : CmuxDialogMetrics.hairline(in: window))
            CATransaction.commit()
        }
    }
}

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
        heightConstraint?.constant = CmuxDialogMetrics.hairline(in: window)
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
        let config = NSImage.SymbolConfiguration(pointSize: TypeScale.Base.detail, weight: TypeScale.emphasis)
        image = NSImage(systemSymbolName: "xmark", accessibilityDescription: CmuxDialogStrings.cancel)?.withSymbolConfiguration(config)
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
