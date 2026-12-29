import AppKit
import CmuxNextDesign

/// A round or pill button of the Chief's profile page: its fill follows hover and press, and the
/// keyboard's focus ring follows its shape.
@MainActor
class HomeChiefCardButton: NSButton {
    private(set) var isHovering = false
    private(set) var isPressed = false
    private var hover: PointerHover?

    init(cornerRadius: CGFloat) {
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        hover = PointerHover(self) { [weak self] hovering in
            guard let self else { return }
            isHovering = hovering
            applyTheme()
        }
        hover?.isHoverable = { [weak self] in self?.isEnabled == true }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Draws the button's state, in its theme.
    func applyTheme() {}

    override var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            hover?.refresh()
            if !isEnabled { isPressed = false }
            applyTheme()
        }
    }

    override func layout() {
        super.layout()
        hover?.refresh()
    }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        guard isPressed != flag else { return }
        isPressed = flag
        applyTheme()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hover?.refresh()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    struct FocusRingPathKey: Equatable {
        let bounds: NSRect
        let radius: CGFloat
    }

    private(set) var cachedFocusRingPath: (key: FocusRingPathKey, path: NSBezierPath)?

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        let radius = layer?.cornerRadius ?? 0
        let key = FocusRingPathKey(bounds: bounds, radius: radius)
        let path: NSBezierPath
        if let cached = cachedFocusRingPath, cached.key == key {
            path = cached.path
        } else {
            path = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
            cachedFocusRingPath = (key, path)
        }
        path.fill()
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

/// The Chief profile's tabs:
/// - In the V3 popover (`segmented: true`): a full-width 2-segment pill track (`Controls | Computer`)
///   with an elevated active segment thumb.
/// - On the expanded computer page (`segmented: false`): quiet compact pill tabs (`Details | Computer`).
@MainActor
final class HomeChiefSettingsTabs: NSStackView {
    typealias Tab = HomeChiefProfileTab

    /// A tab was chosen by the person (not by ``select(_:)``).
    var onPick: (Tab) -> Void = { _ in }
    let segmented: Bool
    private(set) var selected: Tab = .details
    private var pills: [(tab: Tab, pill: Pill)] = []
    /// The tabs on show (popover: Controls | Computer; expanded page: Details | Computer).
    var shown: [Tab] = Tab.allCases {
        didSet { for (tab, pill) in pills { pill.isHidden = !shown.contains(tab) } }
    }

    init(segmented: Bool = false) {
        self.segmented = segmented
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = 2
        if segmented {
            distribution = .fillEqually
            edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
            wantsLayer = true
            layer?.cornerCurve = .continuous
        }
        setAccessibilityRole(.radioGroup)
        for tab in Tab.allCases {
            let pill = Pill(title: tab.title, segmented: segmented, target: self, action: #selector(picked(_:)))
            pills.append((tab, pill))
            addArrangedSubview(pill)
        }
        select(segmented ? .settings : .details)
        applyTrackTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTrackTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTrackTheme()
    }

    private func applyTrackTheme() {
        guard segmented else { return }
        let track = Metrics.buttonContainer(padding: 2)
        layer?.cornerRadius = track.outerRadius
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            layer?.backgroundColor = Palette.hoverFill.cgColor
            layer?.borderColor = Palette.paneBorder.cgColor
            layer?.borderWidth = Metrics.lineWidth(1 / scale)
        }
    }

    func select(_ tab: Tab) {
        guard selected != tab || pills.contains(where: { $0.pill.isChosen != ($0.tab == tab) }) else { return }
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

    private final class Pill: HomeChiefCardButton {
        static let height: CGFloat = 26
        static let padding: CGFloat = 10
        private let segmented: Bool
        private let text: String
        private struct TitleKey: Equatable {
            let font: NSFont, red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat
        }
        private var shadowPathSize: CGSize?
        private var renderedTitleKey: TitleKey?
        var isChosen = false { didSet { if isChosen != oldValue { applyTheme() } } }

        private var labelFont: NSFont {
            segmented
                ? Typography.system(size: TypeScale.detail, weight: TypeScale.regular)
                : Typography.system(size: TypeScale.field, weight: TypeScale.regular)
        }

        init(title: String, segmented: Bool, target: AnyObject, action: Selector) {
            self.segmented = segmented
            text = title
            super.init(cornerRadius: Metrics.buttonCornerRadius)
            self.target = target
            self.action = action
            setAccessibilityRole(.radioButton)
            setAccessibilityLabel(title)
            heightAnchor.constraint(equalToConstant: Self.height).isActive = true
            if !segmented {
                let width = ceil((title as NSString).size(withAttributes: [.font: labelFont]).width) + 2 * Self.padding
                widthAnchor.constraint(equalToConstant: width).isActive = true
            }
            applyTheme()
        }

        override func applyTheme() {
            layer?.cornerRadius = Metrics.buttonCornerRadius
            setAccessibilityValue(isChosen)
            let scale = window?.backingScaleFactor ?? 2
            let font = labelFont
            let isDark = themeTokens.isDark
            performWithTheme {
                if segmented {
                    if isChosen {
                        layer?.backgroundColor = (isDark ? ChromeHover.raisedHoverFill : Palette.surfaceBackground.withAlphaComponent(0.96)).cgColor
                        layer?.borderColor = Palette.paneBorder.cgColor
                        layer?.borderWidth = Metrics.lineWidth(1 / scale)
                        layer?.shadowColor = Palette.shadow.cgColor
                        layer?.shadowOpacity = isDark ? 0.28 : 0.12
                        layer?.shadowRadius = 2
                        layer?.shadowOffset = CGSize(width: 0, height: -1)
                    } else {
                        layer?.backgroundColor = isPressed ? Palette.pressedFill.cgColor : nil
                        layer?.borderWidth = 0
                        layer?.shadowOpacity = 0
                    }
                } else {
                    layer?.backgroundColor = isChosen || isPressed ? Palette.hoverFill.cgColor : nil
                }
                let ink = isChosen || isHovering || isPressed ? Palette.textPrimary : Palette.textSecondary
                var resolved: NSColor?
                effectiveAppearance.performAsCurrentDrawingAppearance { resolved = ink.usingColorSpace(.extendedSRGB) }
                let key = resolved.map { TitleKey(font: font, red: $0.redComponent, green: $0.greenComponent, blue: $0.blueComponent, alpha: $0.alphaComponent) }
                if key == nil || renderedTitleKey != key || attributedTitle.length != text.utf16.count {
                    attributedTitle = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: ink, .paragraphStyle: Self.centeredStyle])
                    renderedTitleKey = key
                }
            }
            updateShadowPath()
        }

        private static let centeredStyle: NSParagraphStyle = {
            let s = NSMutableParagraphStyle()
            s.alignment = .center
            return (s.copy() as? NSParagraphStyle) ?? s
        }()

        override func layout() {
            super.layout()
            updateShadowPath()
        }

        private func updateShadowPath() {
            guard segmented, isChosen, bounds.width > 0, bounds.height > 0 else {
                layer?.shadowPath = nil
                shadowPathSize = nil
                return
            }
            if shadowPathSize == bounds.size, layer?.shadowPath != nil { return }
            shadowPathSize = bounds.size
            let r = min(Metrics.buttonCornerRadius, min(bounds.width, bounds.height) / 2)
            layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: r, cornerHeight: r, transform: nil)
        }
    }
}
