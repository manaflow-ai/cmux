import AppKit
import CmuxAgentBrands
import CmuxNextDesign

/// A borderless clickable region (footer hints, the back chip, the foot's buttons).
final class PaletteClickView: NSView {
    var onClick: (() -> Void)?
    var fillsBackground = false {
        didSet { if fillsBackground != oldValue { needsDisplay = true } }
    }
    /// Concentric fill radius supplied by an enclosing container (such as `PaletteScopeBarView`); nil uses `Metrics.buttonCornerRadius`.
    var fillCornerRadius: CGFloat? {
        didSet { if fillCornerRadius != oldValue { needsDisplay = true } }
    }
    /// The foot's buttons: a capsule of the hover fill under the pointer (Yab's foot button, ink 0.06), at once.
    var highlightsOnHover = false {
        didSet {
            if highlightsOnHover != oldValue { updateTrackingAreas() }
        }
    }
    private var isHovered = false {
        didSet { if isHovered != oldValue { needsDisplay = true } }
    }
    private var hoverArea: NSTrackingArea?
    private var cachedFillPath: (bounds: NSRect, radius: CGFloat, path: NSBezierPath)?

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    /// VoiceOver's press runs what a click runs (the foot's buttons are accessibility buttons).
    override func accessibilityPerformPress() -> Bool {
        guard let onClick else { return false }
        onClick()
        return true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // Its own area only: removing every area also dropped AppKit's tool-tip areas.
        keepVisibleRectTrackingArea(&hoverArea, options: [.mouseEnteredAndExited, .activeAlways], enabled: highlightsOnHover)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { isHovered = false }
    }

    func fillPath(radius: CGFloat) -> NSBezierPath {
        if let cached = cachedFillPath, cached.bounds == bounds, cached.radius == radius { return cached.path }
        let path = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        cachedFillPath = (bounds, radius, path)
        return path
    }

    override func draw(_ dirtyRect: NSRect) {
        if highlightsOnHover {
            guard isHovered else { return }
            performWithTheme {
                Palette.hoverFill.setFill()
                // A capsule inside the foot's capsule pill, concentric with it (radius-allow: Yab's foot button).
                fillPath(radius: bounds.height / 2).fill()
            }
            return
        }
        guard fillsBackground else { return }
        performWithTheme {
            Palette.selectionFill.setFill()
            let radius = fillCornerRadius ?? Metrics.buttonCornerRadius(fitting: bounds.size)
            fillPath(radius: radius).fill()
        }
    }
}

/// The preview pane right of the list (`experiments.palettePreview`): the highlighted row's icon and title, then an
/// "Information" list of its facts (``PaletteFacts``), label left in the secondary tone, value right, every other line
/// on a faint fill. The facts are read for the row shown only, when it changes or the results reload.
final class PalettePreviewPaneView: NSView {
    struct ColorKey: Equatable {
        let red, green, blue, alpha: CGFloat
        @MainActor init?(_ color: NSColor, in appearance: NSAppearance) {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.extendedSRGB) }
            guard let resolved else { return nil }
            red = resolved.redComponent; green = resolved.greenComponent; blue = resolved.blueComponent; alpha = resolved.alphaComponent
        }
    }

    struct ThemeKey: Equatable {
        let separator: ColorKey
        let textSecondary: ColorKey
        let hoverFill: ColorKey
        let lineCount: Int
        let scale: CGFloat
    }

    struct LayoutKey: Equatable {
        let bounds: CGRect
        let shownID: String?
        let shownVersion: Int
        let shownCount: Int
        let dividerThickness: CGFloat
        let listInset: CGFloat
        let rowHeight: CGFloat
        let iconBox: CGFloat
        let actionsMenuRowHeight: CGFloat
        let space2: CGFloat
        let space3: CGFloat
        let cornerRadius: CGFloat
        let titleFont: NSFont?
        let headingFont: NSFont?
        let bodyFont: NSFont?
        let scale: CGFloat
    }

    private let hairline = NSView()
    private let icon = NSImageView()
    private let titleLabel = PaletteText.label(Typography.bodyEmphasized)
    private let heading = PaletteText.label(Typography.caption, tone: .secondary)
    /// Reused lines, grown to the most facts shown; lines past the shown facts hide.
    private var lines: [(fill: NSView, label: PaletteLabel, value: PaletteLabel)] = []
    private var cachedLabelWidths: [CGFloat] = []
    private var cachedLabelFont: NSFont?
    private var shownCount = 0
    private var shownID: String?
    private var shownVersion = -1
    private(set) var appliedThemeKey: ThemeKey?
    private(set) var appliedLayoutKey: LayoutKey?

    nonisolated override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        hairline.wantsLayer = true
        icon.imageScaling = .scaleProportionallyDown
        heading.stringValue = PaletteStrings.previewInformation
        [hairline, icon, titleLabel, heading].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Shows `item` (nil: an empty pane). `version` is the results version: the same row in reloaded results reads
    /// its facts again (a renamed workspace), the same row in the same results reads nothing.
    func show(_ item: PaletteItem?, version: Int) {
        guard item?.id != shownID || version != shownVersion else { return }
        shownID = item?.id
        shownVersion = version
        let nextTitle = item?.title ?? ""
        if titleLabel.stringValue != nextTitle { titleLabel.stringValue = nextTitle }
        icon.image = item.flatMap { item in
            item.brand.flatMap { AgentBrandCatalog.templateImage(brand: $0, size: Metrics.iconSize) }
                ?? PaletteText.symbol(item.symbol ?? "command", size: Metrics.iconSize)
        }
        let facts = item.map(PaletteFacts.of) ?? []
        while lines.count < facts.count {
            let line = (fill: NSView(), label: PaletteText.label(Typography.body, tone: .secondary), value: PaletteText.label(Typography.body))
            line.fill.wantsLayer = true
            line.value.alignment = .right
            line.value.lineBreakMode = .byTruncatingMiddle
            [line.fill, line.label, line.value].forEach(addSubview)
            lines.append(line)
        }
        cachedLabelWidths.removeAll(keepingCapacity: true)
        for (index, line) in lines.enumerated() {
            let shown = index < facts.count
            let nextLabel = shown ? facts[index].label : ""
            let nextValue = shown ? facts[index].value : ""
            if line.label.stringValue != nextLabel { line.label.stringValue = nextLabel }
            if line.value.stringValue != nextValue { line.value.stringValue = nextValue }
            let nextTip = shown ? nextValue : nil
            if line.value.toolTip != nextTip { line.value.toolTip = nextTip }
        }
        shownCount = facts.count
        if heading.isHidden != facts.isEmpty { heading.isHidden = facts.isEmpty }
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let sep = Palette.separator, sec = Palette.textSecondary, hover = Palette.hoverFill
            let themeKey: ThemeKey? = if let sepKey = ColorKey(sep, in: effectiveAppearance),
                                         let secKey = ColorKey(sec, in: effectiveAppearance),
                                         let hovKey = ColorKey(hover, in: effectiveAppearance) {
                ThemeKey(separator: sepKey, textSecondary: secKey, hoverFill: hovKey, lineCount: lines.count, scale: scale)
            } else {
                nil
            }
            if let themeKey, appliedThemeKey == themeKey { return }
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let sepCG = sep.cgColor, hoverCG = hover.cgColor, clearCG = NSColor.clear.cgColor
                if hairline.layer?.backgroundColor != sepCG { hairline.layer?.backgroundColor = sepCG }
                icon.contentTintColor = sec
                for (index, line) in lines.enumerated() {
                    let bg = index.isMultiple(of: 2) ? hoverCG : clearCG
                    if line.fill.layer?.backgroundColor != bg { line.fill.layer?.backgroundColor = bg }
                }
            }
            appliedThemeKey = themeKey
        }
        let dividerThickness = Metrics.dividerThickness, listInset = PaletteLayout.listInset
        let rowHeight = PaletteLayout.rowHeight, iconBox = PaletteLayout.iconBox
        let lineHeight = PaletteLayout.actionsMenuRowHeight
        let space2 = Metrics.space2, space3 = Metrics.space3
        let inset = listInset + space2
        let left = dividerThickness + inset, width = max(0, bounds.width - left - inset)
        let cornerRadius = PaletteLayout.nestedCornerRadius(inset: inset, fitting: NSSize(width: width, height: lineHeight))
        let bodyFont = lines.first?.label.font
        let layoutKey = LayoutKey(
            bounds: bounds, shownID: shownID, shownVersion: shownVersion, shownCount: shownCount,
            dividerThickness: dividerThickness, listInset: listInset, rowHeight: rowHeight, iconBox: iconBox,
            actionsMenuRowHeight: lineHeight, space2: space2, space3: space3, cornerRadius: cornerRadius,
            titleFont: titleLabel.font, headingFont: heading.font, bodyFont: bodyFont, scale: scale
        )
        if appliedLayoutKey == layoutKey { return }
        let hairlineFrame = NSRect(x: 0, y: 0, width: dividerThickness, height: bounds.height)
        if hairline.frame != hairlineFrame { hairline.frame = hairlineFrame }
        // The selection's icon and title on top, as its row draws them.
        var y = listInset
        let iconFrame = NSRect(x: left + space2, y: y + (rowHeight - iconBox) / 2, width: iconBox, height: iconBox)
        if icon.frame != iconFrame { icon.frame = iconFrame }
        let titleX = iconFrame.maxX + space3
        let titleHeight = PaletteText.height(titleLabel)
        let titleFrame = pixelAligned(NSRect(x: titleX, y: y + (rowHeight - titleHeight) / 2,
                                             width: max(0, left + width - space2 - titleX), height: titleHeight))
        if titleLabel.frame != titleFrame { titleLabel.frame = titleFrame }
        y += rowHeight + space3
        let headingHeight = PaletteText.height(heading)
        let headingFrame = pixelAligned(NSRect(x: left + space2, y: y, width: max(0, width - space2 * 2), height: headingHeight))
        if heading.frame != headingFrame { heading.frame = headingFrame }
        y += headingHeight + space2
        if bodyFont != cachedLabelFont {
            cachedLabelFont = bodyFont
            cachedLabelWidths.removeAll(keepingCapacity: true)
        }
        let textHeight = lines.first.map { PaletteText.height($0.label) } ?? 0
        for (index, line) in lines.enumerated() {
            let hidden = index >= shownCount
            if line.fill.isHidden != hidden { line.fill.isHidden = hidden }
            if line.label.isHidden != hidden { line.label.isHidden = hidden }
            if line.value.isHidden != hidden { line.value.isHidden = hidden }
            guard !hidden else { continue }
            let frame = NSRect(x: left, y: y, width: width, height: lineHeight)
            if line.fill.frame != frame { line.fill.frame = frame }
            if line.fill.layer?.cornerCurve != .continuous { line.fill.layer?.cornerCurve = .continuous }
            if line.fill.layer?.cornerRadius != cornerRadius { line.fill.layer?.cornerRadius = cornerRadius }
            if cachedLabelWidths.count <= index {
                cachedLabelWidths.append(PaletteText.fittingWidth(line.label))
            }
            let textY = y + (lineHeight - textHeight) / 2
            let labelWidth = min(cachedLabelWidths[index], width * 0.45)
            let labelFrame = pixelAligned(NSRect(x: left + space2, y: textY, width: labelWidth, height: textHeight))
            if line.label.frame != labelFrame { line.label.frame = labelFrame }
            let valueX = labelFrame.maxX + space3
            let valueFrame = pixelAligned(NSRect(x: valueX, y: textY, width: max(0, left + width - space2 - valueX), height: textHeight))
            if line.value.frame != valueFrame { line.value.frame = valueFrame }
            y += lineHeight
        }
        appliedLayoutKey = layoutKey
    }
}
