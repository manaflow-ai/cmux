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

    /// The button's frame is the shape it draws (its layer's fill and corner), so layout sizes the frame itself. An
    /// image-only NSButton otherwise reports its SF Symbol's alignment insets, and a side constraint then drew a circle
    /// as an oval up to 8.5 pt taller than wide.
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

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

/// The Chief profile's tabs as Messages' info pane draws Info · Backgrounds · Photos (cmux issue 74459 follow-up): a row of
/// text tabs at the groups' leading edge, the chosen one on a filled pill. Rest: secondary ink, no fill. Hover: primary ink
/// on the hover fill. Press: the pressed fill. Chosen: primary ink, emphasized, on the pressed fill. Keyboard focus: the
/// system ring around the pill. The pill's corner is every button's (``Metrics/buttonCornerRadius``).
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
        spacing = HomeChiefInfoPane.tabGap
        setAccessibilityRole(.radioGroup)
        for tab in Tab.allCases {
            let pill = Pill(title: tab.title, target: self, action: #selector(picked(_:)))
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

    /// One text tab: its name, padded, on a pill while chosen.
    private final class Pill: HomeChiefCardButton {
        private let label = ThemedLabel(labelWithString: "")
        var isChosen = false { didSet { applyTheme() } }

        init(title: String, target: AnyObject, action: Selector) {
            super.init(cornerRadius: Metrics.buttonCornerRadius)
            self.target = target
            self.action = action
            self.title = ""
            setAccessibilityRole(.radioButton)
            setAccessibilityLabel(title)
            label.stringValue = title
            label.alignment = .center
            label.lineBreakMode = .byClipping
            label.setAccessibilityElement(false)
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            // The pill is as wide as its name at the chosen (emphasized) weight, so choosing a tab moves nothing.
            let widest = (title as NSString).size(withAttributes: [.font: Self.font(chosen: true)]).width.rounded(.up)
            NSLayoutConstraint.activate([
                widthAnchor.constraint(equalToConstant: widest + 2 * HomeChiefInfoPane.tabPadding),
                heightAnchor.constraint(equalToConstant: HomeChiefInfoPane.tabHeight),
                label.centerXAnchor.constraint(equalTo: centerXAnchor), label.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
            applyTheme()
        }

        static func font(chosen: Bool) -> NSFont {
            Typography.system(size: TypeScale.body, weight: chosen ? TypeScale.emphasis : TypeScale.regular)
        }

        override func applyTheme() {
            setAccessibilityValue(isChosen)
            label.font = Self.font(chosen: isChosen)
            performWithTheme {
                let fill: NSColor? = isPressed || isChosen ? Palette.pressedFill : isHovering ? Palette.hoverFill : nil
                layer?.backgroundColor = fill?.cgColor
                let ink = isChosen || isHovering ? Palette.textPrimary : Palette.textSecondary
                label.themeColor = { ink }
            }
        }
    }
}
