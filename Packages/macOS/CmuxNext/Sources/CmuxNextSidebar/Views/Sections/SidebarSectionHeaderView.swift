import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// The title row of a titled pinned section. A click collapses or expands
/// it; the chevron shows on hover and while collapsed.
final class SidebarSectionHeaderView: NSView {
    var onPress: (() -> Void)?
    var onContextMenu: ((NSEvent, NSView) -> Void)?

    private let name = ChromeLabel(labelWithString: "")
    let chevron = DecorativeImageView() // AXExpanded says what it draws
    private var collapsed = false
    /// How far the section's item rows end past this header (`SidebarRegionMetrics.trailingTrim`): the chevron
    /// centers on the items' trailing column, not on its own frame's.
    var trailingTrim: CGFloat = 0 { didSet { if trailingTrim != oldValue { needsLayout = true } } }
    /// Set by the hover owner (`PointerHover`, cx-3wu5).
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

    private struct InkKey: Equatable {
        let name: ColorKey
        let chevron: ColorKey
        let scale: CGFloat
    }

    var isHovered = false { didSet { if isHovered != oldValue { updateChevron(); needsDisplay = true } } }
    private var pointerHover: PointerHover?
    private var configuredTitle: String?
    private var configuredCollapsed: Bool?
    private var appliedChevron: (collapsed: Bool, size: CGFloat)?
    private var cachedTitleHeight: (text: String, font: NSFont, height: CGFloat)?
    private var appliedInkKey: InkKey?
    var resolveChevron: @MainActor (Bool) -> NSImage? = { SidebarStyle.chevron(collapsed: $0) }
    var measureTitleHeight: @MainActor (ChromeLabel) -> CGFloat = { ceil($0.intrinsicContentSize.height) }
    var onApplyInk: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        name.lineBreakMode = .byTruncatingTail
        name.maximumNumberOfLines = 1
        chevron.alphaValue = 0
        [name, chevron].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.disclosureTriangle)
        pointerHover = PointerHover(self) { [weak self] hovering in self?.isHovered = hovering }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// A drag from a press (window points): true once the region drags.
    var onDragged: ((NSPoint, NSEvent) -> Bool)?
    var onDragEnded: ((NSPoint) -> Void)?
    private var pressLocation: NSPoint?
    private var didDrag = false

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var wantsUpdateLayer: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(title: String, collapsed: Bool) {
        let titleChanged = configuredTitle != title || name.stringValue != title
        let collapsedChanged = configuredCollapsed != collapsed
        guard titleChanged || collapsedChanged else { return }
        configuredTitle = title
        configuredCollapsed = collapsed
        self.collapsed = collapsed
        if titleChanged {
            name.stringValue = title
            cachedTitleHeight = nil
            setAccessibilityLabel(title)
            needsLayout = true
        }
        if collapsedChanged {
            setAccessibilityExpanded(!collapsed)
            setAccessibilityHelp(collapsed ? SectionStrings.expand : SectionStrings.collapse)
            updateChevron()
        }
    }

    private func syncChevronImage(size: CGFloat) {
        if let applied = appliedChevron, applied.collapsed == collapsed, applied.size == size, chevron.image != nil {
            return
        }
        chevron.image = resolveChevron(collapsed)
        appliedChevron = (collapsed, size)
    }

    private func updateChevron() {
        syncChevronImage(size: Metrics.smallIconSize)
        // Fades in place: the chevron stays mounted (stability rule).
        let alpha: CGFloat = collapsed || isHovered ? 1 : 0
        guard chevron.alphaValue != alpha else { return }
        guard window != nil, Motion.canAnimate(in: self) else { chevron.alphaValue = alpha; return }
        Motion.feedback.animate(.hover, in: self) { chevron.animator().alphaValue = alpha }
    }

    override func updateLayer() {
        performWithTheme {
            let nameColor = Palette.textSecondary
            let chevronColor = Palette.textTertiary
            let scale = window?.backingScaleFactor ?? 2
            let inkKey: InkKey?
            if let nKey = ColorKey(nameColor, in: effectiveAppearance),
               let cKey = ColorKey(chevronColor, in: effectiveAppearance) {
                inkKey = InkKey(name: nKey, chevron: cKey, scale: scale)
            } else {
                inkKey = nil
            }
            if inkKey == nil || appliedInkKey != inkKey {
                name.textColor = nameColor
                chevron.contentTintColor = chevronColor
                appliedInkKey = inkKey
                onApplyInk?()
            }
            // A click folds the section: hover shows the row hover fill (cx-qno.17).
            if let layer {
                let radius = SidebarStyle.rowCornerRadius
                if layer.cornerRadius != radius { layer.cornerRadius = radius }
                ChromeHover.paint(layer, isHovered ? Palette.hoverFill : nil, animated: window != nil)
            }
        }
    }

    override func layout() {
        super.layout()
        let b = bounds
        // The fill's gap, then the rows' content inset: the name starts where workspace titles start.
        let inset = SidebarStyle.horizontalInset + SidebarStyle.contentInset
        let font = SidebarStyle.headerFont
        if name.font != font { name.font = font }
        let th: CGFloat
        if let cached = cachedTitleHeight, cached.text == name.stringValue, cached.font == font {
            th = cached.height
        } else {
            th = measureTitleHeight(name)
            cachedTitleHeight = (name.stringValue, font, th)
        }
        let chevronSide = Metrics.smallIconSize
        if chevron.image != nil { syncChevronImage(size: chevronSide) }
        // Its chevron centers on the trailing column its item rows' marks share (Leo 2026-10-28: "the alignment"): an
        // item's fill is inset by `horizontalInset` in a frame `trailingTrim` wider than this header's.
        let rowWidth = b.width - trailingTrim - SidebarStyle.horizontalInset
        chevron.frame = SidebarStyle.trailingColumnFrame(rowWidth: rowWidth, centerY: b.midY, side: chevronSide)
        // The label cell draws inside its frame: the text starts at the inset, with workspace titles.
        let nameX = inset - SidebarStyle.labelCellPadding
        name.frame = NSRect(x: nameX, y: SidebarStyle.textY(name, centerY: b.midY), width: max(0, chevron.frame.minX - Metrics.space2 - nameX), height: th)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// A click toggles on release; a drag moves the section (R77).
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            rightMouseDown(with: event)
            return
        }
        pressLocation = event.locationInWindow
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pressLocation, onDragged?(pressLocation, event) == true else { return }
        didDrag = true
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressLocation = nil; didDrag = false }
        guard pressLocation != nil else { return }
        if didDrag {
            onDragEnded?(event.locationInWindow)
        } else if bounds.contains(convert(event.locationInWindow, from: nil)) {
            onPress?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let onContextMenu else { return super.rightMouseDown(with: event) }
        onContextMenu(event, self)
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }
}
