import AppKit
import CmuxNextDesign

/// Primary (inverted) or tactile secondary action button for the V3 Computer gate card and control bar.
@MainActor
final class HomeChiefActionButton: HomeChiefCardButton {
    var isPrimary: Bool {
        didSet { if isPrimary != oldValue { applyTheme() } }
    }
    private var plainTitle = ""

    override var title: String {
        get { plainTitle }
        set {
            plainTitle = newValue
            setAccessibilityLabel(newValue)
            applyTheme()
            invalidateIntrinsicContentSize()
        }
    }

    override var isEnabled: Bool {
        didSet { applyTheme() }
    }

    init(title: String = "", primary: Bool = false, height: CGFloat = 28, target: AnyObject? = nil, action: Selector? = nil) {
        isPrimary = primary
        plainTitle = title
        super.init(cornerRadius: Metrics.buttonCornerRadius)
        self.target = target
        self.action = action
        setAccessibilityLabel(title)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        heightAnchor.constraint(equalToConstant: height).isActive = true
        applyTheme()
    }

    override var intrinsicContentSize: NSSize {
        let font = titleFont
        let width = ceil((plainTitle as NSString).size(withAttributes: [.font: font]).width)
        return NSSize(width: width + 22, height: bounds.height > 0 ? bounds.height : 28)
    }

    private var titleFont: NSFont {
        Typography.system(size: TypeScale.detail, weight: isPrimary ? TypeScale.emphasis : TypeScale.regular)
    }

    override func applyTheme() {
        layer?.cornerRadius = Metrics.buttonCornerRadius
        let scale = window?.backingScaleFactor ?? 2
        let font = titleFont
        let text = plainTitle
        performWithTheme {
            let fill: NSColor
            let ink: NSColor
            let border: NSColor?
            if isPrimary {
                if !isEnabled {
                    fill = Palette.hoverFill
                    ink = Palette.textTertiary
                } else if isPressed {
                    fill = Palette.accentFill.withAlphaComponent(0.78)
                    ink = Palette.onAccent
                } else if isHovering && DesignSettings.shared.showsHoverFills {
                    fill = Palette.accentFill.withAlphaComponent(0.88)
                    ink = Palette.onAccent
                } else {
                    fill = Palette.accentFill
                    ink = Palette.onAccent
                }
                border = nil
            } else {
                if !isEnabled {
                    fill = Palette.hoverFill
                    ink = Palette.textTertiary
                } else if isPressed {
                    fill = Palette.pressedFill
                    ink = Palette.textPrimary
                } else if isHovering && DesignSettings.shared.showsHoverFills {
                    fill = ChromeHover.raisedHoverFill
                    ink = Palette.textPrimary
                } else {
                    fill = Palette.selectionFill
                    ink = Palette.textPrimary
                }
                border = Palette.paneBorder
            }
            layer?.backgroundColor = fill.cgColor
            layer?.borderColor = border?.cgColor
            layer?.borderWidth = border == nil ? 0 : Metrics.lineWidth(1 / scale)
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            attributedTitle = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: ink, .paragraphStyle: style])
        }
    }
}

/// Quiet inline button for V3 Connections (`Connect` / `Disconnect`) and Automations (`Pause` / `Resume` / `Delete`).
@MainActor
final class HomeChiefQuietActionButton: HomeChiefCardButton {
    var isDestructive = false {
        didSet { if isDestructive != oldValue { applyTheme() } }
    }
    var actionTitle: String {
        get { plainTitle }
        set {
            plainTitle = newValue
            setAccessibilityLabel(newValue)
            applyTheme()
            invalidateIntrinsicContentSize()
        }
    }
    private var plainTitle: String

    init(title: String, destructive: Bool = false, target: AnyObject? = nil, action: Selector? = nil) {
        plainTitle = title
        isDestructive = destructive
        super.init(cornerRadius: Metrics.buttonCornerRadius)
        self.target = target
        self.action = action
        setAccessibilityLabel(title)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        heightAnchor.constraint(equalToConstant: 24).isActive = true
        applyTheme()
    }

    override var intrinsicContentSize: NSSize {
        let font = Typography.system(size: TypeScale.detail, weight: TypeScale.regular)
        let width = ceil((plainTitle as NSString).size(withAttributes: [.font: font]).width)
        return NSSize(width: width + 14, height: 24)
    }

    override func applyTheme() {
        layer?.cornerRadius = Metrics.buttonCornerRadius
        let font = Typography.system(size: TypeScale.detail, weight: TypeScale.regular)
        let text = plainTitle
        performWithTheme {
            let fill: NSColor? = if isPressed {
                Palette.pressedFill
            } else if isHovering && DesignSettings.shared.showsHoverFills {
                Palette.hoverFill
            } else {
                nil
            }
            layer?.backgroundColor = fill?.cgColor
            let ink: NSColor = if isDestructive {
                Palette.danger
            } else if isHovering || isPressed {
                Palette.textPrimary
            } else {
                Palette.textSecondary
            }
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            attributedTitle = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: ink, .paragraphStyle: style])
        }
    }
}

/// The `More Settings…` button: a quiet text button, or (`card`) the popover's last row, drawn as a menu
/// item under a separator, as Control Center's modules end on their `… Settings…` item (cmux issue 78073).
@MainActor
final class HomeChiefFooterButton: HomeChiefCardButton {
    /// The menu item row's height and the space under it, as a menu's last item.
    static let itemHeight: CGFloat = 26
    static let itemBottom: CGFloat = 6
    /// The space between the separator and the lists above it and the item below it.
    static let separatorGap: CGFloat = 5
    private let label = ThemedLabel(labelWithString: "")
    private let card: Bool

    /// The popover's footer: a separator at the rows' label column, then `button` across the popover as a
    /// menu item, its highlight in line with the lists above (``HomeChiefSettingsView/inset``).
    static func bar(_ button: HomeChiefFooterButton) -> NSView {
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        let labelColumn = HomeChiefSettingsView.inset + HomeChiefFormGroup.listHairlineInset
        let separator = HomeChiefHairlineView(horizontalInset: labelColumn, verticalMargin: separatorGap)
        separator.setAccessibilityIdentifier("cmux.home.chief.allSettings.separator")
        bar.addSubview(separator)
        bar.addSubview(button)
        let inset = HomeChiefSettingsView.inset
        NSLayoutConstraint.activate([
            separator.topAnchor.constraint(equalTo: bar.topAnchor),
            separator.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            button.topAnchor.constraint(equalTo: separator.bottomAnchor),
            button.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -itemBottom),
            button.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: inset),
            button.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -inset),
        ])
        return bar
    }

    init(title: String, target: AnyObject? = nil, action: Selector? = nil, card: Bool = false) {
        self.card = card
        super.init(cornerRadius: Metrics.buttonCornerRadius)
        self.target = target
        self.action = action
        self.title = ""
        setAccessibilityLabel(title)
        label.stringValue = title
        // The item's title reads as the rows above: their font and ink (``HomeChiefQuietRowView``), at their label column.
        label.font = card ? Typography.body : Typography.system(size: TypeScale.detail, weight: TypeScale.regular)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        let padding = card ? HomeChiefFormGroup.listHairlineInset : 8
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: card ? Self.itemHeight : 26),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -padding),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyTheme()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override func applyTheme() {
        guard !card else { return applyCardTheme() }
        layer?.cornerRadius = Metrics.buttonCornerRadius
        performWithTheme {
            let fill: NSColor? = if isPressed {
                Palette.pressedFill
            } else if isHovering && DesignSettings.shared.showsHoverFills {
                Palette.hoverFill
            } else {
                nil
            }
            layer?.backgroundColor = fill?.cgColor
            let active = isHovering || isPressed
            label.ink = active ? .primary : .secondary
        }
    }

    /// The menu item: no fill or rim at rest, the rows' primary ink; a menu item's rounded highlight on hover,
    /// deeper on press.
    private func applyCardTheme() {
        layer?.cornerRadius = Metrics.buttonCornerRadius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0
        performWithTheme {
            let fill: NSColor? = if isPressed {
                Palette.pressedFill
            } else if isHovering && DesignSettings.shared.showsHoverFills {
                Palette.hoverFill
            } else {
                nil
            }
            layer?.backgroundColor = fill?.cgColor
            label.ink = .primary
        }
    }
}
