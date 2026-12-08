import AppKit
import CmuxNextDesign
import CmuxNextIcons
import QuartzCore

/// One color dot in the sidebar group editor (No color is outlined; palette dots draw the group palette's color).
@MainActor
final class SidebarGroupSwatchView: NSView {
    let color: GroupColor
    var palette: GroupPalette = .glass { didSet { if oldValue != palette { applyColors() } } }
    var isChosen = false { didSet { if oldValue != isChosen { applyColors() } } }
    var onPick: ((GroupColor) -> Void)?

    private let fill = CALayer()
    private let ring = CALayer()
    private var isHovered = false { didSet { if oldValue != isHovered { applyColors() } } }
    private var pressInside = false

    init(color: GroupColor) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        ring.borderWidth = 1.5
        for sublayer in [ring, fill] {
            sublayer.actions = ["bounds": NSNull(), "position": NSNull(), "cornerRadius": NSNull(), "backgroundColor": NSNull(), "borderColor": NSNull()]
            layer?.addSublayer(sublayer)
        }
        let label = GroupEditorStrings.colorName(color)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(label)
        themedToolTip = label
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        let side = (18 * Typography.pageScale).rounded()
        return NSSize(width: side, height: side)
    }

    override func layout() {
        super.layout()
        let side = min(bounds.width, bounds.height)
        let outer = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
        ring.frame = outer
        ring.cornerRadius = side / 2 // radius-allow: circular color swatch
        let inset = (3 * Typography.pageScale).rounded()
        let inner = outer.insetBy(dx: inset, dy: inset)
        fill.frame = inner
        fill.cornerRadius = inner.width / 2 // radius-allow: circular color swatch
        applyColors()
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    func resetHover() { isHovered = false; pressInside = false }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    func applyColors() {
        performWithTheme {
            let rgb = GroupTint.palette(color).lineRGB(palette: palette)
            fill.backgroundColor = NSColor(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: rgb.alpha).cgColor // colour-allow: GroupTint palette token
            fill.borderWidth = color == .grey ? Metrics.dividerThickness : 0
            fill.borderColor = Palette.textTertiary.cgColor
            ring.borderColor = (isChosen ? Palette.textPrimary : (isHovered ? Palette.separator : NSColor.clear)).cgColor
        }
        setAccessibilityValue(isChosen ? 1 : 0)
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseDown(with event: NSEvent) { pressInside = true }
    override func mouseUp(with event: NSEvent) {
        let clicked = pressInside
        pressInside = false
        if clicked, bounds.contains(convert(event.locationInWindow, from: nil)) { onPick?(color) }
    }

    override func accessibilityPerformPress() -> Bool {
        onPick?(color)
        return true
    }
}

/// The emoji / icon picker button at the end of the swatch row.
@MainActor
final class SidebarGroupIconButton: NSView {
    var onPress: (() -> Void)?
    private let iconView = NSImageView()
    private lazy var hover = ChromeHover(self, behindContent: true)
    private var pressInside = false

    init(label: String) {
        super.init(frame: .zero)
        wantsLayer = true
        iconView.image = NSImage(systemSymbolName: "face.smiling", accessibilityDescription: label)
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: Metrics.smallIconSize, weight: .regular)
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
        themedToolTip = label
        hover.followPointer(onChange: { [weak self] in self?.applyColors() })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        let side = (18 * Typography.pageScale).rounded()
        return NSSize(width: side, height: side)
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        iconView.frame = bounds
        hover.cornerRadius = Metrics.buttonCornerRadius
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    func applyColors() {
        performWithTheme {
            let lit = hover.state.hovering || hover.state.pressed
            iconView.contentTintColor = lit ? Palette.textPrimary : Palette.textSecondary
        }
        hover.cornerRadius = Metrics.buttonCornerRadius
        hover.refresh(animated: false)
    }

    override func mouseDown(with event: NSEvent) {
        pressInside = true
        hover.state.pressed = true
        applyColors()
    }

    override func mouseUp(with event: NSEvent) {
        let clicked = pressInside
        pressInside = false
        hover.state.pressed = false
        applyColors()
        if clicked, bounds.contains(convert(event.locationInWindow, from: nil)) { onPress?() }
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }
}

/// One action row inside the sidebar group editor: optional icon, title, optional trailing shortcut/value.
@MainActor
final class SidebarGroupEditorRowView: NSView {
    let item: SidebarGroupEditorItem
    var onPress: (() -> Void)?
    private let iconView = NSImageView()
    private let titleLabel = ChromeLabel(labelWithString: "")
    private let trailingLabel = ChromeLabel(labelWithString: "")
    private lazy var hover = ChromeHover(self, behindContent: true)
    private var pressInside = false

    init(item: SidebarGroupEditorItem) {
        self.item = item
        super.init(frame: .zero)
        wantsLayer = true
        let iconSide = (14 * Typography.pageScale).rounded()
        iconView.image = item.icon.map { NSImage.icon($0, size: iconSide) }
        iconView.imageScaling = .scaleProportionallyDown
        iconView.isHidden = item.icon == nil
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.stringValue = item.title
        titleLabel.font = Typography.body
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        trailingLabel.stringValue = item.shortcut ?? ""
        trailingLabel.font = Typography.body
        trailingLabel.lineBreakMode = .byClipping
        trailingLabel.maximumNumberOfLines = 1
        trailingLabel.isHidden = item.shortcut == nil
        trailingLabel.setContentHuggingPriority(.required, for: .horizontal)
        trailingLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        trailingLabel.translatesAutoresizingMaskIntoConstraints = false

        let rowStack = NSStackView(views: [iconView, titleLabel, trailingLabel].filter { !$0.isHidden })
        rowStack.orientation = .horizontal
        rowStack.alignment = .centerY
        rowStack.spacing = Metrics.space3
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rowStack)

        let rowHeight = (24 * Typography.pageScale).rounded()
        var constraints = [
            heightAnchor.constraint(equalToConstant: rowHeight),
            rowStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space3),
            rowStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space3),
            rowStack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ]
        if !iconView.isHidden {
            constraints.append(iconView.widthAnchor.constraint(equalToConstant: iconSide))
            constraints.append(iconView.heightAnchor.constraint(equalToConstant: iconSide))
        }
        NSLayoutConstraint.activate(constraints)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(item.title)
        setAccessibilityIdentifier("cmux.sidebar.groupEditor.action.\(item.id)")
        hover.followPointer(onChange: { [weak self] in self?.refreshHover() })
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func refreshHover() {
        hover.cornerRadius = Metrics.buttonCornerRadius
        hover.refresh(animated: false)
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func applyColors() {
        performWithTheme {
            titleLabel.font = Typography.body
            titleLabel.textColor = Palette.textPrimary
            trailingLabel.font = Typography.body
            trailingLabel.textColor = Palette.textTertiary
            iconView.contentTintColor = Palette.textSecondary
        }
        refreshHover()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func layout() {
        super.layout()
        hover.cornerRadius = Metrics.buttonCornerRadius
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard superview != nil, frame.contains(point) else { return nil }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        pressInside = true
        hover.state.pressed = true
        refreshHover()
    }

    override func mouseUp(with event: NSEvent) {
        let clicked = pressInside
        pressInside = false
        hover.state.pressed = false
        refreshHover()
        if clicked, bounds.contains(convert(event.locationInWindow, from: nil)) { onPress?() }
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }
}
