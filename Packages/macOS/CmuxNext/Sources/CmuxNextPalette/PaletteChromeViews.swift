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
    private let hairline = NSView()
    private let icon = NSImageView()
    private let titleLabel = PaletteText.label(Typography.bodyEmphasized)
    private let heading = PaletteText.label(Typography.caption, tone: .secondary)
    /// Reused lines, grown to the most facts shown; lines past the shown facts hide.
    private var lines: [(fill: NSView, label: PaletteLabel, value: PaletteLabel)] = []
    private var shownCount = 0
    private var shownID: String?
    private var shownVersion = -1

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
        titleLabel.stringValue = item?.title ?? ""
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
        for (index, line) in lines.enumerated() {
            let shown = index < facts.count
            line.label.stringValue = shown ? facts[index].label : ""
            line.value.stringValue = shown ? facts[index].value : ""
            line.value.toolTip = shown ? facts[index].value : nil
        }
        shownCount = facts.count
        heading.isHidden = facts.isEmpty
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        performWithTheme {
            hairline.layer?.backgroundColor = Palette.separator.cgColor
            icon.contentTintColor = Palette.textSecondary
            for (index, line) in lines.enumerated() {
                line.fill.layer?.backgroundColor = index.isMultiple(of: 2) ? Palette.hoverFill.cgColor : NSColor.clear.cgColor
            }
        }
        hairline.frame = NSRect(x: 0, y: 0, width: Metrics.dividerThickness, height: bounds.height)
        let inset = PaletteLayout.listInset + Metrics.space2
        let left = Metrics.dividerThickness + inset, width = max(0, bounds.width - left - inset)
        let rowHeight = PaletteLayout.rowHeight
        // The selection's icon and title on top, as its row draws them.
        var y = PaletteLayout.listInset
        let iconBox = PaletteLayout.iconBox
        icon.frame = NSRect(x: left + Metrics.space2, y: y + (rowHeight - iconBox) / 2, width: iconBox, height: iconBox)
        let titleX = icon.frame.maxX + Metrics.space3
        let titleHeight = PaletteText.height(titleLabel)
        titleLabel.frame = pixelAligned(NSRect(x: titleX, y: y + (rowHeight - titleHeight) / 2,
                                               width: max(0, left + width - Metrics.space2 - titleX), height: titleHeight))
        y += rowHeight + Metrics.space3
        let headingHeight = PaletteText.height(heading)
        heading.frame = pixelAligned(NSRect(x: left + Metrics.space2, y: y, width: max(0, width - Metrics.space2 * 2), height: headingHeight))
        y += headingHeight + Metrics.space2
        let lineHeight = PaletteLayout.actionsMenuRowHeight
        for (index, line) in lines.enumerated() {
            let shown = index < shownCount
            line.fill.isHidden = !shown
            line.label.isHidden = !shown
            line.value.isHidden = !shown
            guard shown else { continue }
            let frame = NSRect(x: left, y: y, width: width, height: lineHeight)
            line.fill.frame = frame
            line.fill.layer?.cornerCurve = .continuous
            line.fill.layer?.cornerRadius = PaletteLayout.nestedCornerRadius(inset: inset, fitting: frame.size)
            let textHeight = PaletteText.height(line.label)
            let textY = y + (lineHeight - textHeight) / 2
            let labelWidth = min(PaletteText.fittingWidth(line.label), width * 0.45)
            line.label.frame = pixelAligned(NSRect(x: left + Metrics.space2, y: textY, width: labelWidth, height: textHeight))
            let valueX = line.label.frame.maxX + Metrics.space3
            line.value.frame = pixelAligned(NSRect(x: valueX, y: textY, width: max(0, left + width - Metrics.space2 - valueX), height: textHeight))
            y += lineHeight
        }
    }
}
