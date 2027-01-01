import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// The workspace card's Show details / Hide details control, drawn like the card's tab rows: a
/// disclosure chevron on the rows' icon column, the words on their text column in the
/// secondary ink, and the rows' hover and pressed fill (Leo 2026-11-01: "make the thing a little
/// bit less completely unstyled"). It sits on the card's grid (Lawrence msg 19245): the chevron centers on
/// the icon column, the words start on the text column, and the fill reaches
/// `WorkspaceTabHoverCardRow.fillOutset` past both edges, as a tab row's does.
@MainActor
final class WorkspaceHoverCardDisclosure: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct SizesKey: Equatable {
        let captionSize: CGFloat
        let disclosureHeight: CGFloat
        let iconSize: CGFloat
        let textInset: CGFloat
        let smallIconSize: CGFloat
        let isExpanded: Bool
    }

    private struct LayoutKey: Equatable {
        let bounds: CGRect
        let fillOutset: CGFloat
    }

    private struct ColorsKey: Equatable {
        let secondary: ColorKey
        let scale: CGFloat
    }

    private struct PaintKey: Equatable {
        let fill: ColorKey?
        let scale: CGFloat
    }

    /// A row plus `space1` at the sidebar's density and text size (``SidebarHoverCardMetrics/disclosureHeight``).
    static var height: CGFloat { SidebarRowTokens.current.hoverCard.disclosureHeight }
    private var heightConstraint: NSLayoutConstraint?
    private var chevronX: NSLayoutConstraint?
    private var labelX: NSLayoutConstraint?
    private let chevron = NSImageView()
    private let label = ChromeLabel(labelWithString: "")
    /// The hover and pressed fill, wider than the view by the rows' outset.
    let fillLayer = CALayer()
    private var tracking: NSTrackingArea?
    private var isHovered = false { didSet { if isHovered != oldValue { paint() } } }
    private var pressed = false { didSet { if pressed != oldValue { paint() } } }
    private var appliedSizesKey: SizesKey?
    private var appliedLayoutKey: LayoutKey?
    private var appliedColorsKey: ColorsKey?
    private var appliedPaintKey: PaintKey?
    var onApplySizes: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?
    var onApplyColors: (@MainActor () -> Void)?
    var onPaint: (@MainActor () -> Void)?
    var onPress: (() -> Void)?

    override var isFlipped: Bool { true }

    var title: String {
        get { label.stringValue }
        set {
            guard label.stringValue != newValue else { return }
            label.stringValue = newValue
            setAccessibilityLabel(newValue)
        }
    }

    var isExpanded = false {
        didSet {
            guard isExpanded != oldValue else { return }
            chevron.image = chevronImage(expanded: isExpanded)
            appliedSizesKey = nil
        }
    }
    /// The chevron's image now (tests).
    var shownChevron: NSImage? { chevron.image }
    /// The chevron's two images at the size they were made for, made once, not on every press.
    private var chevronImages: (side: CGFloat, collapsed: NSImage, expanded: NSImage)?

    private func chevronImage(expanded: Bool) -> NSImage {
        let side = Metrics.smallIconSize
        if chevronImages?.side != side {
            chevronImages = (side, NSImage.icon(.disclosureCollapsed, size: side), NSImage.icon(.disclosureExpanded, size: side))
        }
        guard let images = chevronImages else { return NSImage.icon(.disclosureCollapsed, size: side) }
        return expanded ? images.expanded : images.collapsed
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        fillLayer.actions = [
            "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
            "cornerRadius": NSNull(), "cornerCurve": NSNull(), "backgroundColor": NSNull(),
        ]
        fillLayer.cornerRadius = SidebarDensityTokens.rowCornerRadius
        fillLayer.cornerCurve = Metrics.tabCornerCurve // one curve with the rows and tabs (`TabCornerCurve`)
        layer?.masksToBounds = false
        layer?.addSublayer(fillLayer)
        chevron.imageScaling = .scaleProportionallyDown
        chevron.image = chevronImage(expanded: false)
        chevron.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(chevron)
        addSubview(label)
        // The chevron centres on the card's icon column, so the words start where a tab's title does.
        let height = heightAnchor.constraint(equalToConstant: Self.height)
        let chevronX = chevron.centerXAnchor.constraint(equalTo: leadingAnchor, constant: WorkspaceHoverCardView.iconSize / 2)
        let labelX = label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: WorkspaceHoverCardView.textInset)
        (heightConstraint, self.chevronX, self.labelX) = (height, chevronX, labelX)
        NSLayoutConstraint.activate([
            height,
            chevronX,
            chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.widthAnchor.constraint(equalToConstant: Metrics.smallIconSize),
            chevron.heightAnchor.constraint(equalToConstant: Metrics.smallIconSize),
            // The label's alignment rect is its text: the words start on the text column.
            labelX,
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Metrics.space2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applySizes()
        keepVisibleRectTrackingArea(&tracking, options: [.activeAlways, .mouseEnteredAndExited])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Takes the card's sizes at the sidebar's density and text size now; the card runs it on every configure.
    func applySizes() {
        let card = SidebarRowTokens.current.hoverCard
        let iconSize = WorkspaceHoverCardView.iconSize
        let textInset = WorkspaceHoverCardView.textInset
        let smallIconSize = Metrics.smallIconSize
        let key = SizesKey(
            captionSize: card.captionSize,
            disclosureHeight: card.disclosureHeight,
            iconSize: iconSize,
            textInset: textInset,
            smallIconSize: smallIconSize,
            isExpanded: isExpanded
        )
        if appliedSizesKey == key { return }
        let font = Typography.system(.default, size: card.captionSize, weight: .regular)
        if label.font != font { label.font = font }
        if heightConstraint?.constant != card.disclosureHeight { heightConstraint?.constant = card.disclosureHeight }
        if chevronX?.constant != iconSize / 2 { chevronX?.constant = iconSize / 2 }
        if labelX?.constant != textInset { labelX?.constant = textInset }
        // The icon size is a tunable: a new one makes the chevron's images again.
        let image = chevronImage(expanded: isExpanded)
        if chevron.image !== image { chevron.image = image }
        appliedSizesKey = key
        onApplySizes?()
    }

    /// A click from code (tests, the gallery, VoiceOver).
    func performClick(_: Any?) { onPress?() }

    override func layout() {
        super.layout()
        let outset = WorkspaceTabHoverCardRow.fillOutset
        let key = LayoutKey(bounds: bounds, fillOutset: outset)
        if appliedLayoutKey == key { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let frame = bounds.insetBy(dx: -outset, dy: 0)
        if fillLayer.frame != frame { fillLayer.frame = frame }
        CATransaction.commit()
        appliedLayoutKey = key
        onLayoutPass?()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyColors()
    }

    func applyColors() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let secondary = Palette.textSecondary
            let key = ColorKey(secondary).map { ColorsKey(secondary: $0, scale: scale) }
            if key == nil || appliedColorsKey != key {
                label.textColor = secondary
                chevron.contentTintColor = secondary
                appliedColorsKey = key
                onApplyColors?()
            }
        }
        paint()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.activeAlways, .mouseEnteredAndExited])
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        isHovered = false
        pressed = false
    }

    override func mouseEntered(with _: NSEvent) { isHovered = true }
    override func mouseExited(with _: NSEvent) { isHovered = false }
    override func mouseDown(with _: NSEvent) { pressed = true }
    override func mouseUp(with event: NSEvent) {
        defer { pressed = false }
        guard pressed, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onPress?()
    }
    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func accessibilityPerformPress() -> Bool { onPress?(); return onPress != nil }

    private func paint() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let fill = pressed ? Palette.pressedFill : (isHovered ? Palette.hoverFill : .clear)
            let fillKey = fill == .clear ? nil : ColorKey(fill)
            let key: PaintKey? = (fill == .clear || fillKey != nil) ? PaintKey(fill: fillKey, scale: scale) : nil
            if let key, appliedPaintKey == key { return }
            ChromeHover.paint(fillLayer, fill, animated: false)
            appliedPaintKey = key
            onPaint?()
        }
    }
}
