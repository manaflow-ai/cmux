import AppKit
import CmuxNextDesign

/// Primary (inverted) or tactile secondary action button for the V3 Computer gate card and control bar.
@MainActor
final class HomeChiefActionButton: HomeChiefCardButton {
    var isPrimary: Bool {
        didSet { if isPrimary != oldValue { applyTheme() } }
    }
    private var plainTitle = ""
    private var cachedTitleWidth: (title: String, font: NSFont, width: CGFloat)?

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
        let width: CGFloat
        if let cached = cachedTitleWidth, cached.title == plainTitle, cached.font == font {
            width = cached.width
        } else {
            width = ceil((plainTitle as NSString).size(withAttributes: [.font: font]).width)
            cachedTitleWidth = (plainTitle, font, width)
        }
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
            attributedTitle = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: ink, .paragraphStyle: Self.centeredStyle])
        }
    }
    private static let centeredStyle: NSParagraphStyle = { let s = NSMutableParagraphStyle(); s.alignment = .center; return s }()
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
    private var cachedTitleWidth: (title: String, font: NSFont, width: CGFloat)?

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
        let width: CGFloat
        if let cached = cachedTitleWidth, cached.title == plainTitle, cached.font == font {
            width = cached.width
        } else {
            width = ceil((plainTitle as NSString).size(withAttributes: [.font: font]).width)
            cachedTitleWidth = (plainTitle, font, width)
        }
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
            attributedTitle = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: ink, .paragraphStyle: Self.centeredStyle])
        }
    }
    private static let centeredStyle: NSParagraphStyle = { let s = NSMutableParagraphStyle(); s.alignment = .center; return s }()
}

/// The `More settings…` button: a quiet text button, or (`card`) the popover's last card, one row
/// as Messages' info panel ends on its own row.
@MainActor
final class HomeChiefFooterButton: HomeChiefCardButton {
    private let label = ThemedLabel(labelWithString: "")
    private let card: Bool

    /// The popover's footer: `button` across it, in line with the cards above (``HomeChiefSettingsView/inset``).
    static func bar(_ button: HomeChiefFooterButton) -> NSView {
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(button)
        let inset = HomeChiefSettingsView.inset
        NSLayoutConstraint.activate([
            // The body's bottom inset plus this is the gap between two cards.
            button.topAnchor.constraint(equalTo: bar.topAnchor, constant: HomeChiefSettingsView.cardGap - HomeChiefProfileView.popoverBodyBottom),
            button.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -inset),
            button.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: inset),
            button.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -inset),
        ])
        return bar
    }

    init(title: String, target: AnyObject? = nil, action: Selector? = nil, card: Bool = false) {
        self.card = card
        super.init(cornerRadius: card ? HomeChiefFormGroup.corner : Metrics.buttonCornerRadius)
        focusRingType = .exterior
        self.target = target
        self.action = action
        self.title = ""
        setAccessibilityLabel(title)
        label.stringValue = title
        // The card's title reads as a row of the cards above: their font and ink (``HomeChiefQuietRowView``).
        label.font = card ? Typography.body : Typography.system(size: TypeScale.detail, weight: TypeScale.regular)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        let padding = card ? HomeChiefFormGroup.listHairlineInset : 8
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: card ? HomeChiefQuietRowView.cardHeight : 26),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -padding),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyTheme()
    }

    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }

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

    /// The card: the cards' fill and rim (``HomeChiefFormGroup``), the rows' primary ink; on hover the
    /// raised fill the popups lift into (``HomeChiefQuietPopUpButton``), deeper on press.
    private func applyCardTheme() {
        layer?.cornerRadius = HomeChiefFormGroup.corner
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1 / (window?.backingScaleFactor ?? 2)
        performWithTheme {
            let rest = themeTokens.groupFill
            let lightHover = rest.withAlpha(1 - (1 - rest.alpha) * (1 - themeTokens.hoverFill.alpha)).nsColor
            let lightPressed = rest.withAlpha(1 - (1 - rest.alpha) * (1 - themeTokens.pressedFill.alpha)).nsColor
            let fill: NSColor = if isPressed {
                themeTokens.isDark ? Palette.pressedFill : lightPressed
            } else if isHovering && DesignSettings.shared.showsHoverFills {
                themeTokens.isDark ? ChromeHover.raisedHoverFill : lightHover
            } else {
                Palette.groupFill
            }
            layer?.backgroundColor = fill.cgColor
            layer?.borderColor = Palette.groupStroke.cgColor
            label.ink = .primary
        }
    }
}
