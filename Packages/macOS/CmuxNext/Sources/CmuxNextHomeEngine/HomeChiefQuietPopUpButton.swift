import AppKit
import CmuxNextDesign

/// Borderless-at-rest pop-up picker for V3 Controls (`Harness`, `Model`, `Effort`, `Speed`):
/// transparent at rest with right-aligned secondary ink and a quiet trailing chevron, lifting on hover
/// into a subtle bordered control pill. Keeps real `NSPopUpButton` menus, targets, and actions.
@MainActor
final class HomeChiefQuietPopUpButton: NSPopUpButton {
    var isRowHovering = false {
        didSet { if isRowHovering != oldValue { applyTheme() } }
    }
    private var isPointerHovering = false {
        didSet { if isPointerHovering != oldValue { applyTheme() } }
    }
    private var hover: PointerHover?

    override class var cellClass: AnyClass? {
        get { HomeChiefQuietPopUpButtonCell.self }
        set {}
    }

    override init(frame buttonFrame: NSRect, pullsDown flag: Bool) {
        super.init(frame: buttonFrame, pullsDown: flag)
        // NSPopUpButton's init(frame:pullsDown:) instantiates a stock NSPopUpButtonCell directly
        // rather than consulting `cellClass`, so install our borderless right-aligned cell here.
        let customCell = HomeChiefQuietPopUpButtonCell(textCell: "", pullsDown: flag)
        customCell.bezelStyle = .inline
        customCell.isBordered = true
        self.cell = customCell
        bezelStyle = .inline
        isBordered = true
        font = Typography.body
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

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0) }

    override var isEnabled: Bool {
        didSet {
            hover?.refresh()
            applyTheme()
        }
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
        let radius = Metrics.buttonCornerRadius
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }

    private func applyTheme() {
        let cell = cell as? HomeChiefQuietPopUpButtonCell
        let active = isPointerHovering || isRowHovering
        let showPill = isPointerHovering && isEnabled && DesignSettings.shared.showsHoverFills
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            cell?.titleInk = !isEnabled ? Palette.textTertiary : (active ? Palette.textPrimary : Palette.textSecondary)
            cell?.chevronInk = !isEnabled ? Palette.textTertiary : (active ? Palette.textSecondary : Palette.textTertiary)
            cell?.restFill = showPill ? ChromeHover.raisedHoverFill : nil
            cell?.pressedFill = Palette.pressedFill
            cell?.borderColor = showPill ? Palette.paneBorder : nil
            cell?.borderWidth = Metrics.lineWidth(1 / scale)
        }
        needsDisplay = true
    }
}

/// Custom cell for ``HomeChiefQuietPopUpButton``: borderless at rest, right-aligned label, compact
/// trailing chevron, and rounded control pill on hover/press. Inherits all `NSPopUpButtonCell`
/// designated initializers cleanly.
final class HomeChiefQuietPopUpButtonCell: NSPopUpButtonCell {
    static let controlHeight: CGFloat = 24
    static let leadingPadding: CGFloat = 8
    static let trailingPadding: CGFloat = 20
    static let maxWidth: CGFloat = 224

    var titleInk: NSColor?
    var chevronInk: NSColor?
    var restFill: NSColor?
    var pressedFill: NSColor?
    var borderColor: NSColor?
    var borderWidth: CGFloat = 0.5

    private var shownTitle: String { selectedItem?.title ?? title }

    override func cellSize(forBounds rect: NSRect) -> NSSize {
        let font = self.font ?? Typography.system(size: TypeScale.detail, weight: TypeScale.regular)
        let textWidth = ceil((shownTitle as NSString).size(withAttributes: [.font: font]).width)
        let width = min(textWidth + Self.leadingPadding + Self.trailingPadding, Self.maxWidth)
        return NSSize(width: max(width, 44), height: Self.controlHeight)
    }

    override func drawBezel(withFrame frame: NSRect, in controlView: NSView) {
        let radius = Metrics.buttonCornerRadius
        let fill = isHighlighted ? (pressedFill ?? restFill) : restFill
        if let fill {
            let rect = frame.insetBy(dx: 0.5, dy: 0.5)
            let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            fill.setFill()
            path.fill()
            if let borderColor, borderWidth > 0 {
                borderColor.setStroke()
                path.lineWidth = borderWidth
                path.stroke()
            }
        }
        let tint = chevronInk ?? NSColor.secondaryLabelColor
        let config = NSImage.SymbolConfiguration(pointSize: 9.5, weight: TypeScale.emphasis)
            .applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
        guard let chevron = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        else { return }
        let origin = NSPoint(x: frame.maxX - 6 - chevron.size.width, y: frame.midY - chevron.size.height / 2)
        chevron.draw(in: NSRect(origin: origin, size: chevron.size), from: .zero, operation: .sourceOver, fraction: 1,
                     respectFlipped: true, hints: nil)
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let text = shownTitle
        guard !text.isEmpty else { return }
        let font = self.font ?? Typography.system(size: TypeScale.detail, weight: TypeScale.regular)
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        style.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: titleInk ?? NSColor.labelColor,
            .paragraphStyle: style,
        ]
        let insetRect = NSRect(
            x: cellFrame.minX + Self.leadingPadding,
            y: cellFrame.minY,
            width: max(0, cellFrame.width - Self.leadingPadding - Self.trailingPadding),
            height: cellFrame.height
        )
        let size = (text as NSString).size(withAttributes: attributes)
        let drawRect = NSRect(
            x: insetRect.minX,
            y: insetRect.midY - size.height / 2,
            width: insetRect.width,
            height: ceil(size.height)
        )
        (text as NSString).draw(in: drawRect, withAttributes: attributes)
    }
}
