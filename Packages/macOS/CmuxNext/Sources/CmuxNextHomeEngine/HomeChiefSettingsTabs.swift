import AppKit
import CmuxNextDesign

/// A round or pill button of the Chief's profile page: its fill follows hover and press, and the
/// keyboard's focus ring follows its shape.
@MainActor
class HomeChiefCardButton: NSButton {
    private(set) var isHovering = false
    private(set) var isPressed = false
    private var tracking: NSTrackingArea?

    init(cornerRadius: CGFloat) {
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Draws the button's state, in its theme.
    func applyTheme() {}

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        applyTheme()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        applyTheme()
    }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        isPressed = flag
        applyTheme()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        let radius = layer?.cornerRadius ?? 0
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
}

/// A profile card's round close button (or, with another `symbol`, another round glyph button: Expand).
@MainActor
final class HomeChiefCardCloseButton: HomeChiefCardButton {
    init(label: String, target: AnyObject, action: Selector, size: CGFloat = 36, symbolSize: CGFloat = 15, symbol: String = "xmark") {
        super.init(cornerRadius: size / 2)  // radius-allow: a round glyph button (close, Expand) is a circle
        self.target = target
        self.action = action
        title = ""
        imagePosition = .imageOnly
        symbolConfiguration = NSImage.SymbolConfiguration(pointSize: symbolSize, weight: .regular)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        setAccessibilityLabel(label)
        themedToolTip = label
        layer?.borderWidth = 1
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: size), heightAnchor.constraint(equalToConstant: size)])
        applyTheme()
    }

    override func applyTheme() {
        performWithTheme {
            layer?.backgroundColor = (isHovering || isPressed ? Palette.pressedFill : Palette.hoverFill).cgColor
            layer?.borderColor = Palette.paneBorder.cgColor
            contentTintColor = Palette.textPrimary
        }
    }
}

/// The Chief profile's tabs as Messages' contact card draws its actions (cmux issue 74459, "look more like Apple
/// iMessage profiles"): a row of equal rounded tiles, each a glyph over its name. Rest: secondary ink on the group
/// fill. Hover: primary ink. Press: the pressed fill. Selected: primary ink on the pressed fill. Keyboard focus: the
/// system ring around the tile.
@MainActor
final class HomeChiefSettingsTabs: NSStackView {
    typealias Tab = HomeChiefProfileTab

    /// A tab was chosen by the person (not by ``select(_:)``).
    var onPick: (Tab) -> Void = { _ in }
    private(set) var selected: Tab = .details
    private var pills: [(tab: Tab, pill: Pill)] = []
    /// The tabs on show (the expanded computer page has no Settings).
    var shown: [Tab] = Tab.allCases {
        didSet { for (tab, pill) in pills { pill.isHidden = !shown.contains(tab) } }
    }

    init() {
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = Pill.gap
        setAccessibilityRole(.radioGroup)
        for tab in Tab.allCases {
            let pill = Pill(title: tab.title, symbol: tab.symbol, target: self, action: #selector(picked(_:)))
            pills.append((tab, pill))
            addArrangedSubview(pill)
        }
        select(.details)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func select(_ tab: Tab) {
        selected = tab
        for (candidate, pill) in pills { pill.isChosen = candidate == tab }
    }

    /// The tab's button (tests).
    func button(_ tab: Tab) -> NSButton? { pills.first { $0.tab == tab }?.pill }

    @objc private func picked(_ sender: NSButton) {
        guard let tab = pills.first(where: { $0.pill === sender })?.tab else { return }
        select(tab)
        onPick(tab)
    }

    /// One tile: the glyph over the name, centered.
    private final class Pill: HomeChiefCardButton {
        static let width: CGFloat = 84
        static let height: CGFloat = 56
        static let gap: CGFloat = 8
        static let corner: CGFloat = 10
        static var font: NSFont { Typography.system(size: TypeScale.detail, weight: TypeScale.regular) }
        private let glyph = NSImageView()
        private let label = ThemedLabel(labelWithString: "")
        var isChosen = false { didSet { applyTheme() } }

        init(title: String, symbol: String, target: AnyObject, action: Selector) {
            super.init(cornerRadius: Self.corner)
            self.target = target
            self.action = action
            self.title = ""
            setAccessibilityRole(.radioButton)
            setAccessibilityLabel(title)
            glyph.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            glyph.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 17, weight: .medium)
            glyph.setAccessibilityElement(false)
            label.stringValue = title
            label.font = Self.font
            label.alignment = .center
            label.lineBreakMode = .byTruncatingTail
            label.setAccessibilityElement(false)
            let stack = NSStackView(views: [glyph, label])
            stack.orientation = .vertical
            stack.alignment = .centerX
            stack.spacing = 3
            stack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(stack)
            NSLayoutConstraint.activate([
                widthAnchor.constraint(equalToConstant: Self.width), heightAnchor.constraint(equalToConstant: Self.height),
                stack.centerXAnchor.constraint(equalTo: centerXAnchor), stack.centerYAnchor.constraint(equalTo: centerYAnchor),
                label.widthAnchor.constraint(lessThanOrEqualToConstant: Self.width - 8),
            ])
            applyTheme()
        }

        override func applyTheme() {
            setAccessibilityValue(isChosen)
            performWithTheme {
                layer?.backgroundColor = (isPressed || isChosen ? Palette.pressedFill : isHovering ? Palette.hoverFill : Palette.groupFill).cgColor
                // The chosen tile is the strongest: primary ink on the pressed fill. Not the accent, which some themes draw grey.
                let ink = isChosen || isHovering ? Palette.textPrimary : Palette.textSecondary
                // The glyph in the theme's lit ink, as Messages tints its contact card's actions.
                glyph.contentTintColor = Palette.litGlyph
                label.themeColor = { ink }
            }
        }
    }
}
