import AppKit
import CmuxNextDesign

/// The current scope at the start of the search field (prototype styles
/// `PaletteScopeChipStyle`). Shows the top two levels above the root; a
/// click on a chip pops to the level below it, so the top chip leaves its
/// scope. Not in the key loop: the field keeps the keys (Tab is a palette
/// command), and VoiceOver reaches the chips as buttons.
final class PaletteScopeChipsView: NSView {
    /// Pops to level `index` (0 is the root).
    var onPopTo: ((Int) -> Void)?

    private var chips: [PaletteScopeChip] = []
    private var style: PaletteScopeChipStyle = .token
    private var chipViews: [PaletteScopeChipView] = []

    nonisolated override var isFlipped: Bool { true }

    func update(chips: [PaletteScopeChip], style: PaletteScopeChipStyle) {
        let visible = Array(chips.suffix(2))
        guard visible != self.chips || style != self.style else { return }
        self.chips = visible
        self.style = style
        chipViews.forEach { $0.removeFromSuperview() }
        chipViews = visible.enumerated().map { offset, chip in
            let view = PaletteScopeChipView(chip: chip, style: style, isTop: offset == visible.count - 1)
            view.onClick = { [weak self] in self?.onPopTo?(chip.levelIndex - 1) }
            addSubview(view)
            return view
        }
        isHidden = visible.isEmpty
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    /// Width the chips need at `height`.
    func fittingWidth(height: CGFloat) -> CGFloat {
        guard !chipViews.isEmpty else { return 0 }
        return chipViews.map { $0.fittingWidth }.reduce(0, +) + CGFloat(chipViews.count - 1) * Metrics.space2
    }

    override func layout() {
        super.layout()
        var x: CGFloat = 0
        for view in chipViews {
            let width = min(view.fittingWidth, max(0, bounds.width - x))
            let height = view.preferredHeight
            view.frame = NSRect(x: x, y: (bounds.height - height) / 2, width: width, height: height)
            x += width + Metrics.space2
        }
    }
}

/// One chip. `token`: a gray capsule; `header`: icon and semibold title
/// with a hairline after it.
final class PaletteScopeChipView: NSView {
    var onClick: (() -> Void)?

    private let chip: PaletteScopeChip
    private let style: PaletteScopeChipStyle
    private let isTop: Bool
    private var ink: PaletteScopeChipInk
    /// Fixed colors (the before/after snapshot); nil follows Increase Contrast.
    private let fixedInk: PaletteScopeChipInk?
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        @MainActor
        init?(_ color: NSColor, in appearance: NSAppearance) {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.extendedSRGB)
            }
            guard let resolved else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct TextMetricsCache {
        let font: NSFont?
        let width: CGFloat
        let height: CGFloat
    }

    private struct StyleKey: Equatable {
        let iconTint: ColorKey
        let separator: ColorKey
        let fill: ColorKey?
        let borderWidth: CGFloat
        let cornerRadius: CGFloat
        let scale: CGFloat
    }

    private let icon = NSImageView()
    private let label: PaletteLabel
    private let rule = NSView()
    private var cachedTextMetrics: TextMetricsCache?
    private var appliedStyleKey: StyleKey?
    var measureText: @MainActor (PaletteLabel) -> (width: CGFloat, height: CGFloat) = {
        (PaletteText.fittingWidth($0), PaletteText.height($0))
    }
    var onApplyStyle: (@MainActor () -> Void)?

    init(chip: PaletteScopeChip, style: PaletteScopeChipStyle, isTop: Bool, ink fixedInk: PaletteScopeChipInk? = nil) {
        self.fixedInk = fixedInk
        self.chip = chip
        self.style = style
        self.isTop = isTop
        ink = fixedInk ?? PaletteScopeChipInk.ink(isTop: isTop, increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
        label = PaletteText.label(style == .header ? Typography.bodyEmphasized : Typography.caption, tone: ink.text)
        super.init(frame: .zero)
        wantsLayer = true
        label.stringValue = chip.title
        icon.image = PaletteText.symbol(chip.symbol, size: Metrics.iconSize)
        rule.wantsLayer = true
        rule.isHidden = style != .header || !isTop
        [icon, label, rule].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(PaletteStrings.chipAccessibility(chip.title))
        // The chip shows its title: no tooltip (a1315's cut 2). VoiceOver hears where a click goes.
        setAccessibilityHelp(isTop ? nil : PaletteStrings.backTo(chip.title))
        setAccessibilityIdentifier("palette.scopeChip.\(chip.scope.rawValue)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    nonisolated override var isFlipped: Bool { true }

    /// The icon's square: matches row glyphs (`Metrics.iconSize`) so the scope chip icon lines up with the list below.
    static var iconBox: CGFloat { Metrics.iconSize }

    /// Leading padding inside a `.token` chip: aligns the chip's leading icon with `PaletteLayout.gutter`
    /// while the chip itself sits `PaletteLayout.scopeChipInset` from the card's leading edge.
    private var tokenLeadingPadding: CGFloat { max(Metrics.space3, PaletteLayout.gutter - PaletteLayout.scopeChipInset) }
    /// Trailing padding inside a `.token` chip: gives the label optical clearance from the concentric corner curve.
    private var tokenTrailingPadding: CGFloat { max(tokenLeadingPadding, Metrics.space4 + Metrics.space2) }

    private func resolvedTextMetrics() -> (width: CGFloat, height: CGFloat) {
        let font = label.font
        if let cached = cachedTextMetrics, cached.font == font {
            return (cached.width, cached.height)
        }
        let measured = measureText(label)
        cachedTextMetrics = TextMetricsCache(font: font, width: measured.width, height: measured.height)
        return measured
    }

    var preferredHeight: CGFloat {
        let textHeight = resolvedTextMetrics().height
        return style == .token
            ? max(textHeight + Metrics.space2, PaletteLayout.searchHeight - PaletteLayout.scopeChipInset * 2)
            : max(textHeight, Metrics.iconSize)
    }

    var fittingWidth: CGFloat {
        let padding = style == .token ? tokenLeadingPadding + tokenTrailingPadding : 0
        let ruleSpace = rule.isHidden ? 0 : Metrics.space4 + Metrics.dividerThickness
        return padding + Self.iconBox + Metrics.space2 + resolvedTextMetrics().width + ruleSpace
    }

    override func mouseDown(with event: NSEvent) { onClick?() }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }

    override func layout() {
        super.layout()
        let ink = fixedInk ?? PaletteScopeChipInk.ink(isTop: isTop, increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
        if ink != self.ink {
            self.ink = ink
            label.tone = ink.text
        }
        performWithTheme {
            let iconColor = ink.icon.color
            let separatorColor = Palette.separator
            let fillColor: NSColor? = if style == .token {
                switch ink.fill {
                case .none: nil
                case .selection: Palette.selectionFill
                case .halfSelection:
                    // Half the fill's own alpha (what PaletteScopeChipContrastTests measures).
                    Palette.selectionFill.withAlphaComponent(Palette.selectionFill.alphaComponent * 0.5)
                }
            } else {
                nil
            }
            let borderWidth: CGFloat = style == .token && ink.outlined ? Metrics.dividerThickness : 0
            let cornerRadius: CGFloat = style == .token ? PaletteLayout.scopeChipCornerRadius(fitting: bounds.size) : 0
            let scale = window?.backingScaleFactor ?? 2
            let fillKey = fillColor.flatMap { ColorKey($0, in: effectiveAppearance) }
            let styleKey: StyleKey?
            if let iconKey = ColorKey(iconColor, in: effectiveAppearance),
               let sepKey = ColorKey(separatorColor, in: effectiveAppearance),
               (fillColor == nil || fillKey != nil) {
                styleKey = StyleKey(
                    iconTint: iconKey,
                    separator: sepKey,
                    fill: fillKey,
                    borderWidth: borderWidth,
                    cornerRadius: cornerRadius,
                    scale: scale
                )
            } else {
                styleKey = nil
            }
            if styleKey == nil || appliedStyleKey != styleKey {
                icon.contentTintColor = iconColor
                effectiveAppearance.performAsCurrentDrawingAppearance {
                    rule.layer?.backgroundColor = separatorColor.cgColor
                    layer?.backgroundColor = fillColor?.cgColor
                    if style == .token {
                        layer?.borderColor = separatorColor.cgColor
                        layer?.borderWidth = borderWidth
                        layer?.cornerCurve = .continuous
                        layer?.cornerRadius = cornerRadius
                    } else {
                        layer?.borderWidth = 0
                    }
                }
                appliedStyleKey = styleKey
                onApplyStyle?()
            }
        }
        let leadingInset = style == .token ? tokenLeadingPadding : 0
        let trailingInset = style == .token ? tokenTrailingPadding : 0
        let iconSize = Self.iconBox
        icon.frame = NSRect(x: leadingInset, y: (bounds.height - iconSize) / 2, width: iconSize, height: iconSize)
        let labelHeight = resolvedTextMetrics().height
        let ruleSpace = rule.isHidden ? 0 : Metrics.space4 + Metrics.dividerThickness
        let labelX = icon.frame.maxX + Metrics.space2
        label.frame = pixelAligned(NSRect(x: labelX, y: (bounds.height - labelHeight) / 2,
                                          width: max(0, bounds.width - labelX - trailingInset - ruleSpace), height: labelHeight))
        let ruleHeight = Metrics.iconSize
        rule.frame = NSRect(x: bounds.width - Metrics.dividerThickness, y: (bounds.height - ruleHeight) / 2,
                            width: Metrics.dividerThickness, height: ruleHeight)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
        needsDisplay = true
    }
}

/// "Search Tabs ⇥" at the right of the field while the query is a scope's
/// keyword. A click enters the scope like Tab.
final class PaletteKeywordHintView: NSView {
    var onClick: (() -> Void)?
    /// Yab's right end hint: the words at 13.5 in the muted ink, 8 before the ⇥ plate.
    private struct HintMeasureCache {
        let text: String
        let font: NSFont?
        let width: CGFloat
        let height: CGFloat
        let inset: CGFloat
    }

    private let label = PaletteText.label(PaletteLayout.rowFont, tone: .secondary)
    private let keys = PaletteKeycapsView()
    private var configuredTitle: String?
    private var hasConfigured = false
    private var cachedMeasure: HintMeasureCache?
    var measureHint: @MainActor (PaletteLabel) -> (width: CGFloat, height: CGFloat, inset: CGFloat) = {
        (PaletteText.fittingWidth($0), PaletteText.height($0), PaletteText.textInset($0))
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        keys.keycaps = ["⇥"]
        [label, keys].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    nonisolated override var isFlipped: Bool { true }

    func update(title: String?) {
        guard !hasConfigured || title != configuredTitle else { return }
        hasConfigured = true
        configuredTitle = title
        isHidden = title == nil
        let text = title.map(PaletteStrings.keywordHint) ?? ""
        if label.stringValue != text {
            label.stringValue = text
            cachedMeasure = nil
        }
        setAccessibilityLabel(text)
        needsLayout = true
    }

    private func resolvedHintMetrics() -> (width: CGFloat, height: CGFloat, inset: CGFloat) {
        let text = label.stringValue
        let font = label.font
        if let cached = cachedMeasure, cached.text == text, cached.font == font {
            return (cached.width, cached.height, cached.inset)
        }
        let measured = measureHint(label)
        cachedMeasure = HintMeasureCache(text: text, font: font, width: measured.width, height: measured.height, inset: measured.inset)
        return measured
    }

    /// The words' text, 8, the plate; the label's frame starts its cell's inset before the text.
    var fittingWidth: CGFloat {
        let metrics = resolvedHintMetrics()
        return metrics.width - metrics.inset * 2 + PaletteLayout.hintWordsToKeys + keys.intrinsicContentSize.width
    }

    override func mouseDown(with event: NSEvent) { onClick?() }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }

    override func layout() {
        super.layout()
        label.refreshFont()
        let metrics = resolvedHintMetrics()
        let inset = metrics.inset
        let labelSize = NSSize(width: metrics.width, height: metrics.height)
        let keySize = keys.intrinsicContentSize
        label.frame = pixelAligned(NSRect(x: -inset, y: (bounds.height - labelSize.height) / 2, width: labelSize.width, height: labelSize.height))
        keys.frame = pixelAligned(NSRect(x: labelSize.width - inset * 2 + PaletteLayout.hintWordsToKeys, y: (bounds.height - keySize.height) / 2,
                                         width: keySize.width, height: keySize.height))
    }
}
