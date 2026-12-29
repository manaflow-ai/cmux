import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// Borderless-at-rest pop-up picker matching the Chief Settings V3 minimal control card
/// (`chief-settings-lab.html` V3 `.sel`): transparent at rest with right-aligned secondary ink and
/// Apple's up and down pop-up chevrons, lifting on hover into a tactile 26px control pill with hairline
/// border, top inner specular highlight, and subtle drop shadow. Keeps real `NSPopUpButton` menus,
/// targets, actions, and accessibility without letting AppKit draw a stock `.inline` bezel or
/// double-chevron indicator.
@MainActor
final class HomeChiefQuietPopUpButton: NSPopUpButton {
    private struct ColorKey: Equatable {
        let r, g, b, a: CGFloat
        init(_ color: NSColor) {
            let resolved = color.usingColorSpace(.sRGB) ?? color
            r = resolved.redComponent; g = resolved.greenComponent; b = resolved.blueComponent; a = resolved.alphaComponent
        }
    }

    private struct AppliedThemeKey: Equatable {
        let isDarkTheme: Bool
        let titleInk, chevronInk, pressedFill: ColorKey
        let hoverFill, borderColor: ColorKey?
        let borderWidth: CGFloat
    }

    /// Visible pill height (26pt, matching V3 `.sel { height: 26px }`) plus 1pt top/bottom shadow room.
    static let pillInset: CGFloat = 1
    static let pillHeight: CGFloat = 26
    static let controlHeight: CGFloat = pillHeight + pillInset * 2
    static let leadingPadding: CGFloat = 9
    private static let rightTruncatingStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        style.lineBreakMode = .byTruncatingTail
        return style
    }()
    private static let darkControlShadow: NSShadow = {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.32) // colour-allow: subtle black control drop shadow matching V3 --control-shadow
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowBlurRadius = 2
        return shadow
    }()
    private static let lightControlShadow: NSShadow = {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.08) // colour-allow: subtle black control drop shadow matching V3 --control-shadow
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowBlurRadius = 2
        return shadow
    }()
    static let textChevronGap: CGFloat = 5
    static let chevronSide: CGFloat = 12
    static let trailingPadding: CGFloat = 5
    static let maxWidth: CGFloat = 216

    var isRowHovering = false {
        didSet { if isRowHovering != oldValue { applyTheme() } }
    }
    private(set) var isPointerHovering = false {
        didSet { if isPointerHovering != oldValue { applyTheme() } }
    }
    private var hover: PointerHover?
    private var titleInk: NSColor = .secondaryLabelColor
    private var chevronInk: NSColor = .tertiaryLabelColor
    private var hoverFill: NSColor?
    private var pressedFill: NSColor = .controlAccentColor
    private var borderColor: NSColor?
    private var borderWidth: CGFloat = 0.5
    private var isDarkTheme = true
    private var cachedTitleSize: (title: String, font: NSFont, size: NSSize)?
    private var cachedTintedMark: (ink: ColorKey, image: NSImage)?
    private var cachedPillPath: (rect: NSRect, radius: CGFloat, path: NSBezierPath)?
    private var cachedStrokePath: (rect: NSRect, borderWidth: CGFloat, radius: CGFloat, path: NSBezierPath)?
    private var appliedThemeKey: AppliedThemeKey?
    var onApplyTheme: (@MainActor () -> Void)?
    var measureTitleSize: @MainActor (String, NSFont) -> NSSize = { text, font in
        (text as NSString).size(withAttributes: [.font: font, .paragraphStyle: HomeChiefQuietPopUpButton.rightTruncatingStyle])
    }

    override init(frame buttonFrame: NSRect, pullsDown flag: Bool) {
        super.init(frame: buttonFrame, pullsDown: flag)
        isBordered = false
        bezelStyle = .regularSquare
        (cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        font = Typography.system(size: TypeScale.detail, weight: TypeScale.regular)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hover = PointerHover(self) { [weak self] hovering in
            self?.isPointerHovering = hovering
        }
        hover?.isHoverable = { [weak self] in self?.isEnabled == true }
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // Force `draw(_:)` so AppKit never swaps in a stock CoreUI bezel or double-chevron sublayer.
    override var wantsUpdateLayer: Bool { false }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0) }

    override var isEnabled: Bool {
        didSet {
            hover?.refresh()
            applyTheme()
        }
    }

    /// Keep the full title in the menu and for accessibility when space is tight.
    var compactTitle: ((NSMenuItem) -> String?)?

    private var shownTitle: String {
        guard let item = selectedItem else { return title }
        return compactTitle?(item) ?? item.title
    }

    private func measuredTitleSize(for title: String, font: NSFont) -> NSSize {
        if let cached = cachedTitleSize, cached.title == title, cached.font == font {
            return cached.size
        }
        let size = measureTitleSize(title, font)
        cachedTitleSize = (title, font, size)
        return size
    }

    override var intrinsicContentSize: NSSize {
        let font = self.font ?? Typography.system(size: TypeScale.detail, weight: TypeScale.regular)
        let textWidth = ceil(measuredTitleSize(for: shownTitle, font: font).width)
        let trailing = Self.textChevronGap + Self.chevronSide + Self.trailingPadding + Self.pillInset
        let leading = Self.pillInset + Self.leadingPadding
        let width = min(textWidth + leading + trailing, Self.maxWidth)
        return NSSize(width: max(width, 52), height: Self.controlHeight)
    }

    override func removeAllItems() {
        super.removeAllItems()
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func addItem(withTitle title: String) {
        super.addItem(withTitle: title)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func addItems(withTitles itemTitles: [String]) {
        super.addItems(withTitles: itemTitles)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func insertItem(withTitle title: String, at index: Int) {
        super.insertItem(withTitle: title, at: index)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func synchronizeTitleAndSelectedItem() {
        super.synchronizeTitleAndSelectedItem()
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func selectItem(at index: Int) {
        super.selectItem(at: index)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func select(_ item: NSMenuItem?) {
        super.select(item)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: Self.pillInset, dy: Self.pillInset) }

    func pillPath(for rect: NSRect, radius: CGFloat) -> NSBezierPath {
        if let cached = cachedPillPath, cached.rect == rect, cached.radius == radius { return cached.path }
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        cachedPillPath = (rect, radius, path)
        return path
    }

    func strokePath(for pillRect: NSRect, borderWidth: CGFloat, radius: CGFloat) -> NSBezierPath {
        if let cached = cachedStrokePath, cached.rect == pillRect, cached.borderWidth == borderWidth, cached.radius == radius {
            return cached.path
        }
        let insetRadius = Metrics.cornerRadius(nestedIn: radius, inset: borderWidth / 2)
        let path = NSBezierPath(roundedRect: pillRect.insetBy(dx: borderWidth / 2, dy: borderWidth / 2),
                                xRadius: insetRadius, yRadius: insetRadius)
        path.lineWidth = borderWidth
        cachedStrokePath = (pillRect, borderWidth, radius, path)
        return path
    }

    override func drawFocusRingMask() {
        pillPath(for: focusRingMaskBounds, radius: Metrics.buttonCornerRadius).fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = Metrics.buttonCornerRadius
        let pillRect = bounds.insetBy(dx: Self.pillInset, dy: Self.pillInset)
        let highlighted = cell?.isHighlighted == true
        let fill = highlighted ? pressedFill : hoverFill
        if let fill {
            let path = pillPath(for: pillRect, radius: radius)
            // Tactile drop shadow matching V3 `--control-shadow` (`0 1px 2px`).
            NSGraphicsContext.saveGraphicsState()
            (isDarkTheme ? Self.darkControlShadow : Self.lightControlShadow).set()
            fill.setFill()
            path.fill()
            NSGraphicsContext.restoreGraphicsState()

            // Subtle top inner specular highlight matching V3 `inset 0 1px 0`.
            NSGraphicsContext.saveGraphicsState()
            path.addClip()
            let topHighlight = NSColor.white.withAlphaComponent(isDarkTheme ? 0.055 : 0.75) // colour-allow: subtle white specular top edge matching V3 --control-shadow
            topHighlight.setFill()
            NSRect(x: pillRect.minX, y: pillRect.minY, width: pillRect.width, height: max(borderWidth, 0.5)).fill()
            NSGraphicsContext.restoreGraphicsState()

            if let borderColor, borderWidth > 0 {
                let stroke = strokePath(for: pillRect, borderWidth: borderWidth, radius: radius)
                borderColor.setStroke()
                stroke.stroke()
            }
        }

        let chevronRect = NSRect(
            x: pillRect.maxX - Self.trailingPadding - Self.chevronSide,
            y: pillRect.midY - Self.chevronSide / 2,
            width: Self.chevronSide,
            height: Self.chevronSide
        )
        // Apple's pop-up mark, an up and a down chevron (Messages' info panel, System Settings' forms).
        let markSize = Self.mark?.size ?? chevronRect.size
        let markRect = NSRect(x: (chevronRect.midX - markSize.width / 2).rounded(), y: (chevronRect.midY - markSize.height / 2).rounded(),
                              width: markSize.width, height: markSize.height)
        tintedMark(for: chevronInk).draw(in: markRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)

        let text = shownTitle
        guard !text.isEmpty else { return }
        let font = self.font ?? Typography.system(size: TypeScale.detail, weight: TypeScale.regular)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: titleInk,
            .paragraphStyle: Self.rightTruncatingStyle,
        ]
        let trailing = Self.textChevronGap + Self.chevronSide + Self.trailingPadding
        let textRect = NSRect(
            x: pillRect.minX + Self.leadingPadding,
            y: pillRect.minY,
            width: max(0, pillRect.width - Self.leadingPadding - trailing),
            height: pillRect.height
        )
        let textSize = measuredTitleSize(for: text, font: font)
        let drawRect = NSRect(
            x: textRect.minX,
            y: textRect.midY - textSize.height / 2,
            width: textRect.width,
            height: ceil(textSize.height)
        )
        (text as NSString).draw(in: drawRect, withAttributes: attributes)
    }

    /// `chevron.up.chevron.down` at the mark's size; nil where the symbol is missing (the cmux chevron then).
    private static let mark: NSImage? = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: markPointSize, weight: .semibold))
    static let markPointSize: CGFloat = 9

    private func tintedMark(for ink: NSColor) -> NSImage {
        let key = ColorKey(ink)
        if let cached = cachedTintedMark, cached.ink == key { return cached.image }
        let mark = Self.mark ?? NSImage.icon(.disclosureExpanded, size: Self.chevronSide)
        let image = Self.tinted(mark, color: ink)
        cachedTintedMark = (key, image)
        return image
    }

    private static func tinted(_ image: NSImage, color: NSColor) -> NSImage {
        let tinted = NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            color.setFill()
            rect.fill(using: .sourceIn)
            return true
        }
        tinted.isTemplate = false
        return tinted
    }

    func applyTheme() {
        let active = isPointerHovering || isRowHovering
        let showPill = isPointerHovering && isEnabled && DesignSettings.shared.showsHoverFills
        let scale = window?.backingScaleFactor ?? 2
        let nextBorderWidth = Metrics.lineWidth(1 / scale)
        performWithTheme {
            let nextDark = themeTokens.isDark
            let nextTitleInk = !isEnabled ? Palette.textTertiary : (active ? Palette.textPrimary : Palette.textSecondary)
            let nextChevronInk = !isEnabled ? Palette.textTertiary : (active ? Palette.textSecondary : Palette.textTertiary)
            let nextHoverFill = showPill ? ChromeHover.raisedHoverFill : nil
            let nextPressedFill = Palette.pressedFill
            let nextBorderColor = showPill ? Palette.paneBorder : nil
            let key = AppliedThemeKey(
                isDarkTheme: nextDark,
                titleInk: ColorKey(nextTitleInk),
                chevronInk: ColorKey(nextChevronInk),
                pressedFill: ColorKey(nextPressedFill),
                hoverFill: nextHoverFill.map(ColorKey.init),
                borderColor: nextBorderColor.map(ColorKey.init),
                borderWidth: nextBorderWidth
            )
            guard appliedThemeKey != key else { return }
            appliedThemeKey = key
            isDarkTheme = nextDark
            titleInk = nextTitleInk
            chevronInk = nextChevronInk
            hoverFill = nextHoverFill
            pressedFill = nextPressedFill
            borderColor = nextBorderColor
            borderWidth = nextBorderWidth
            needsDisplay = true
            onApplyTheme?()
        }
    }
}
