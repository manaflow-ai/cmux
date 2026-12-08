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

/// Left-aligned `More settings ↗` footer button for the V3 minimal control card.
@MainActor
final class HomeChiefFooterButton: HomeChiefCardButton {
    private let label = ThemedLabel(labelWithString: "")
    private let arrow = NSImageView()

    /// Hairlined footer bar with `button` left-aligned at the bottom of the V3 popover.
    static func bar(_ button: HomeChiefFooterButton) -> NSView {
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        let divider = HomeChiefHairlineView(horizontalInset: 0, verticalMargin: 0)
        bar.addSubview(divider)
        bar.addSubview(button)
        NSLayoutConstraint.activate([
            divider.topAnchor.constraint(equalTo: bar.topAnchor),
            divider.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            button.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 8),
            button.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -8),
            button.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 10),
            button.trailingAnchor.constraint(lessThanOrEqualTo: bar.trailingAnchor, constant: -10),
        ])
        return bar
    }

    init(title: String, target: AnyObject? = nil, action: Selector? = nil) {
        super.init(cornerRadius: Metrics.buttonCornerRadius)
        self.target = target
        self.action = action
        self.title = ""
        setAccessibilityLabel(title)
        label.stringValue = title
        label.font = Typography.system(size: TypeScale.detail, weight: TypeScale.regular)
        label.translatesAutoresizingMaskIntoConstraints = false
        arrow.image = NSImage(systemSymbolName: "arrow.up.right", accessibilityDescription: nil)
        arrow.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: TypeScale.emphasis)
        arrow.setAccessibilityElement(false)
        arrow.translatesAutoresizingMaskIntoConstraints = false
        let row = NSStackView(views: [label, arrow])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 5
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyTheme()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override func applyTheme() {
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
            arrow.contentTintColor = active ? Palette.textPrimary : Palette.textSecondary
        }
    }
}
