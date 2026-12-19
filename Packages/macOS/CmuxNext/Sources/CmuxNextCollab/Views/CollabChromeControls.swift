public import AppKit
import CmuxNextDesign

/// Reusable native AppKit pill/icon button following cmux's fill-only pressed state (`design/pressed-state.md`)
/// and `emil-ui-polish` minimum hit area and constant font weight rules.
final class CollabChromeButton: NSView {
    private var chromeHover: ChromeHover?
    private let label = NSTextField(labelWithString: "")
    private let iconView = NSImageView()
    private let stack = NSStackView()
    private let buttonCornerRadius: CGFloat

    /// Called when the user activates the button via click or keyboard.
    var onPress: (() -> Void)?

    /// Whether the button accepts interaction.
    var isEnabled = true {
        didSet {
            if oldValue != isEnabled { applyTheme() }
        }
    }

    /// Whether the button currently represents a selected/active state.
    var isSelected = false {
        didSet {
            chromeHover?.state.selected = isSelected
            if oldValue != isSelected { applyTheme() }
        }
    }

    /// Whether the button draws a primary accent fill (used for primary actions such as Send).
    var isProminent = false {
        didSet {
            chromeHover?.paintsFill = !isProminent
            applyTheme()
        }
    }

    /// Button text label.
    var title: String {
        get { label.stringValue }
        set {
            label.stringValue = newValue
            label.isHidden = newValue.isEmpty
            if !newValue.isEmpty { setAccessibilityLabel(newValue) }
        }
    }

    /// Optional leading SF Symbol name.
    var symbolName: String? {
        didSet { updateSymbol() }
    }

    init(
        title: String = "",
        symbolName: String? = nil,
        accessibilityLabel: String? = nil,
        cornerRadius: CGFloat = Metrics.controlCornerRadius
    ) {
        self.symbolName = symbolName
        buttonCornerRadius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
        let hover = ChromeHover(self, cornerRadius: cornerRadius)
        hover.followPointer(isHoverable: { [weak self] in self?.isEnabled == true })
        chromeHover = hover

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        iconView.imageScaling = .scaleProportionallyDown
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)
        iconView.isHidden = symbolName == nil

        label.font = Typography.body
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.stringValue = title
        label.isHidden = title.isEmpty

        stack.addArrangedSubview(iconView)
        stack.addArrangedSubview(label)

        let horizontalPad: CGFloat = title.isEmpty ? Metrics.space1 : 10
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: horizontalPad),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -horizontalPad),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(accessibilityLabel ?? title)
        updateSymbol()
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { isEnabled }

    override func layout() {
        super.layout()
        chromeHover?.layout()
        if isProminent {
            layer?.cornerRadius = buttonCornerRadius
            layer?.cornerCurve = .continuous
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    override func becomeFirstResponder() -> Bool {
        chromeHover?.state.focused = true
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        chromeHover?.state.focused = false
        return super.resignFirstResponder()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        chromeHover?.state.pressed = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled else { return }
        let local = convert(event.locationInWindow, from: nil)
        chromeHover?.state.pressed = bounds.contains(local)
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        let local = convert(event.locationInWindow, from: nil)
        chromeHover?.state.pressed = false
        if bounds.contains(local) { onPress?() }
    }

    override func keyDown(with event: NSEvent) {
        guard isEnabled else { return super.keyDown(with: event) }
        if event.keyCode == 36 || event.keyCode == 49 {
            onPress?()
        } else {
            super.keyDown(with: event)
        }
    }

    private func updateSymbol() {
        guard let symbolName else {
            iconView.image = nil
            iconView.isHidden = true
            return
        }
        let config = NSImage.SymbolConfiguration(pointSize: Metrics.smallIconSize, weight: .regular)
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityLabel())?
            .withSymbolConfiguration(config)
        image?.isTemplate = true
        iconView.image = image
        iconView.isHidden = false
    }

    func applyTheme() {
        performWithTheme {
            chromeHover?.state.selected = isSelected
            chromeHover?.paintsFill = !isProminent
            chromeHover?.refresh(animated: false)
            if isProminent {
                layer?.backgroundColor = (isEnabled ? Palette.accentFill : Palette.hoverFill).cgColor
                let fg = isEnabled ? Palette.onAccent : Palette.textTertiary
                label.textColor = fg
                iconView.contentTintColor = fg
            } else {
                layer?.backgroundColor = nil
                let fg: NSColor = if !isEnabled {
                    Palette.textTertiary
                } else if isSelected {
                    Palette.textPrimary
                } else {
                    Palette.textSecondary
                }
                label.textColor = fg
                iconView.contentTintColor = fg
            }
        }
    }
}

/// Hairline separator respecting `appearance.borders = none` (`Palette.separator` + `Metrics.lineWidth(1)`).
final class CollabHairlineView: NSView {
    private var thicknessConstraint: NSLayoutConstraint?

    init(vertical: Bool = false) {
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        let constraint = vertical
            ? widthAnchor.constraint(equalToConstant: Metrics.lineWidth(1))
            : heightAnchor.constraint(equalToConstant: Metrics.lineWidth(1))
        constraint.isActive = true
        thicknessConstraint = constraint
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

    func applyTheme() {
        performWithTheme {
            thicknessConstraint?.constant = Metrics.lineWidth(1)
            layer?.backgroundColor = Palette.separator.cgColor
        }
    }
}

/// Inline status, reconnection, or revocation banner displayed at the top of `CollabChannelStageView`.
@MainActor
final class CollabBannerView: NSView {
    var onDismiss: (() -> Void)?

    private let textLabel = NSTextField(labelWithString: "")
    private let dismissButton = CollabChromeButton(title: CollabStrings.dismiss)
    private var isDanger = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        textLabel.font = Typography.caption
        textLabel.lineBreakMode = .byTruncatingTail
        textLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(textLabel)

        dismissButton.translatesAutoresizingMaskIntoConstraints = false
        dismissButton.onPress = { [weak self] in self?.onDismiss?() }
        addSubview(dismissButton)

        NSLayoutConstraint.activate([
            textLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space4),
            textLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            textLabel.trailingAnchor.constraint(lessThanOrEqualTo: dismissButton.leadingAnchor, constant: -Metrics.space2),

            dismissButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space3),
            dismissButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            dismissButton.heightAnchor.constraint(equalToConstant: 24),
        ])
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(text: String, isDanger: Bool, dismissible: Bool) {
        textLabel.stringValue = text
        self.isDanger = isDanger
        dismissButton.isHidden = !dismissible
        applyTheme()
    }

    func applyTheme() {
        performWithTheme {
            layer?.backgroundColor = (isDanger ? Palette.danger.withAlphaComponent(0.12) : Palette.hoverFill).cgColor
            textLabel.textColor = isDanger ? Palette.danger : Palette.textSecondary
            dismissButton.applyTheme()
        }
    }
}
