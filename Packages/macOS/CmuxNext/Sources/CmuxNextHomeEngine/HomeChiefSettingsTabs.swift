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
    struct ThemeState: Equatable {
        let backgroundColor: CGColor
        let borderColor: CGColor
        let tintColor: CGColor
    }
    private(set) var appliedThemeState: ThemeState?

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
            let bg = (isHovering || isPressed ? Palette.pressedFill : Palette.hoverFill).cgColor
            let border = Palette.paneBorder.cgColor
            let tint = Palette.textPrimary
            let state = ThemeState(backgroundColor: bg, borderColor: border, tintColor: tint.cgColor)
            guard appliedThemeState != state else { return }
            appliedThemeState = state
            if layer?.backgroundColor != bg { layer?.backgroundColor = bg }
            if layer?.borderColor != border { layer?.borderColor = border }
            if contentTintColor != tint { contentTintColor = tint }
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
    struct TrackThemeState: Equatable {
        let cornerRadius: CGFloat
        let backgroundColor: CGColor
        let borderColor: CGColor
        let borderWidth: CGFloat
    }
    private(set) var appliedTrackTheme: TrackThemeState?
    /// The tabs on show (popover: Controls | Computer; expanded page: Details | Computer).
    var shown: [Tab] = Tab.allCases {
        didSet {
            guard shown != oldValue else { return }
            for (tab, pill) in pills {
                let hidden = !shown.contains(tab)
                if pill.isHidden != hidden { pill.isHidden = hidden }
            }
        }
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
        let radius = Metrics.buttonContainer(padding: 2).outerRadius
        let borderWidth = Metrics.lineWidth(1 / (window?.backingScaleFactor ?? 2))
        performWithTheme {
            let bg = Palette.hoverFill.cgColor
            let border = Palette.paneBorder.cgColor
            let state = TrackThemeState(cornerRadius: radius, backgroundColor: bg, borderColor: border, borderWidth: borderWidth)
            guard appliedTrackTheme != state else { return }
            appliedTrackTheme = state
            if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
            if layer?.backgroundColor != bg { layer?.backgroundColor = bg }
            if layer?.borderColor != border { layer?.borderColor = border }
            if layer?.borderWidth != borderWidth { layer?.borderWidth = borderWidth }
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
        private struct LayerState: Equatable {
            let cornerRadius: CGFloat
            let backgroundColor: CGColor?
            let borderColor: CGColor?
            let borderWidth: CGFloat
            let shadowColor: CGColor?
            let shadowOpacity: Float
            let shadowRadius: CGFloat
            let shadowOffset: CGSize
        }
        private var shadowPathSize: CGSize?
        private var renderedTitleKey: TitleKey?
        private var appliedLayerState: LayerState?
        private var appliedAccessibilityChosen: Bool?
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
            if appliedAccessibilityChosen != isChosen {
                appliedAccessibilityChosen = isChosen
                setAccessibilityValue(isChosen)
            }
            let radius = Metrics.buttonCornerRadius
            let scale = window?.backingScaleFactor ?? 2
            let font = labelFont
            let isDark = themeTokens.isDark
            performWithTheme {
                let nextLayer: LayerState
                if segmented {
                    if isChosen {
                        nextLayer = LayerState(
                            cornerRadius: radius,
                            backgroundColor: (isDark ? ChromeHover.raisedHoverFill : Palette.surfaceBackground.withAlphaComponent(0.96)).cgColor,
                            borderColor: Palette.paneBorder.cgColor,
                            borderWidth: Metrics.lineWidth(1 / scale),
                            shadowColor: Palette.shadow.cgColor,
                            shadowOpacity: isDark ? 0.28 : 0.12,
                            shadowRadius: 2,
                            shadowOffset: CGSize(width: 0, height: -1))
                    } else {
                        nextLayer = LayerState(
                            cornerRadius: radius, backgroundColor: isPressed ? Palette.pressedFill.cgColor : nil,
                            borderColor: nil, borderWidth: 0, shadowColor: nil, shadowOpacity: 0, shadowRadius: 0, shadowOffset: .zero)
                    }
                } else {
                    nextLayer = LayerState(
                        cornerRadius: radius, backgroundColor: isChosen || isPressed ? Palette.hoverFill.cgColor : nil,
                        borderColor: nil, borderWidth: 0, shadowColor: nil, shadowOpacity: 0, shadowRadius: 0, shadowOffset: .zero)
                }
                if appliedLayerState != nextLayer {
                    appliedLayerState = nextLayer
                    if layer?.cornerRadius != nextLayer.cornerRadius { layer?.cornerRadius = nextLayer.cornerRadius }
                    if layer?.backgroundColor != nextLayer.backgroundColor { layer?.backgroundColor = nextLayer.backgroundColor }
                    if let bc = nextLayer.borderColor, layer?.borderColor != bc { layer?.borderColor = bc }
                    if layer?.borderWidth != nextLayer.borderWidth { layer?.borderWidth = nextLayer.borderWidth }
                    if let sc = nextLayer.shadowColor, layer?.shadowColor != sc { layer?.shadowColor = sc }
                    if layer?.shadowOpacity != nextLayer.shadowOpacity { layer?.shadowOpacity = nextLayer.shadowOpacity }
                    if nextLayer.shadowOpacity > 0 {
                        if layer?.shadowRadius != nextLayer.shadowRadius { layer?.shadowRadius = nextLayer.shadowRadius }
                        if layer?.shadowOffset != nextLayer.shadowOffset { layer?.shadowOffset = nextLayer.shadowOffset }
                    }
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
                if layer?.shadowPath != nil { layer?.shadowPath = nil }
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
