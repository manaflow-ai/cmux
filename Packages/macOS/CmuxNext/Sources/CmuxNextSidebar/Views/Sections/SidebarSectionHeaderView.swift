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
    var isHovered = false { didSet { if isHovered != oldValue { updateChevron(); needsDisplay = true } } }
    private var pointerHover: PointerHover?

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
        name.stringValue = title
        self.collapsed = collapsed
        setAccessibilityLabel(title)
        setAccessibilityExpanded(!collapsed)
        setAccessibilityHelp(collapsed ? SectionStrings.expand : SectionStrings.collapse)
        updateChevron()
        needsLayout = true
    }

    private func updateChevron() {
        chevron.image = SidebarStyle.chevron(collapsed: collapsed)
        // Fades in place: the chevron stays mounted (stability rule).
        let alpha: CGFloat = collapsed || isHovered ? 1 : 0
        guard chevron.alphaValue != alpha else { return }
        guard window != nil, Motion.canAnimate(in: self) else { chevron.alphaValue = alpha; return }
        Motion.feedback.animate(.hover, in: self) { chevron.animator().alphaValue = alpha }
    }

    /// The name's ink and the chevron's tint. They follow the theme alone, so they are set where a theme arrives
    /// (the theme hook, the move into a window), never in `updateLayer()`: a view written while the layers
    /// display is displayed again in a second pass of the same frame, and an image view's tint marks it on every
    /// set, equal or not (display-pass audit, macOS 27.2.1).
    private func paintParts() {
        performWithTheme {
            name.textColor = Palette.textSecondary
            chevron.setTint(Palette.textTertiary)
        }
    }

    override func updateLayer() {
        performWithTheme {
            // A click folds the section: hover shows the row hover fill (cx-qno.17).
            if let layer {
                layer.cornerRadius = SidebarStyle.rowCornerRadius
                ChromeHover.paint(layer, isHovered ? Palette.hoverFill : nil, animated: window != nil)
            }
        }
    }

    override func layout() {
        super.layout()
        let b = bounds
        // The fill's gap, then the rows' content inset: the name starts where workspace titles start.
        let inset = SidebarStyle.horizontalInset + SidebarStyle.contentInset
        name.font = SidebarStyle.headerFont
        let th = ceil(name.intrinsicContentSize.height)
        let chevronSide = Metrics.smallIconSize
        // Its chevron centers on the trailing column its item rows' marks share (Leo 2026-10-28: "the alignment"): an
        // item's fill is inset by `horizontalInset` in a frame `trailingTrim` wider than this header's.
        let rowWidth = b.width - trailingTrim - SidebarStyle.horizontalInset
        chevron.frame = SidebarStyle.trailingColumnFrame(rowWidth: rowWidth, centerY: b.midY, side: chevronSide)
        // The label cell draws inside its frame: the text starts at the inset, with workspace titles.
        let nameX = inset - SidebarStyle.labelCellPadding
        name.frame = NSRect(x: nameX, y: SidebarStyle.textY(name, centerY: b.midY), width: max(0, chevron.frame.minX - Metrics.space2 - nameX), height: th)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paintParts()
        needsDisplay = true
    }

    /// The first paint of the parts: in a window the view has its theme scope and its appearance.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { paintParts() }
    }

    /// A click toggles on release; a drag moves the section (R77).
    override func mouseDown(with event: NSEvent) {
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
        if didDrag { onDragEnded?(event.locationInWindow) } else { onPress?() }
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
