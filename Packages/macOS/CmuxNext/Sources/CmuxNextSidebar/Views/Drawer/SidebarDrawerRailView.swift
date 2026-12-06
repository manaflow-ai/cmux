import AppKit
import CmuxNextDesign
import CmuxNextIcons
import QuartzCore

/// Leading vertical mode rail inside the expanded sidebar drawer.
///
/// Displays stacked icon-and-label mode tiles (Threads, Activity, Inbox, Spaces, Archived) with
/// live attention badges, and a back arrow at the bottom-left to return to the workspace list.
final class SidebarDrawerRailView: NSView {
    var onSelectMode: ((SidebarDrawerMode) -> Void)?
    var onClose: (() -> Void)?
    var onHorizontalScroll: ((ProfileSwipeTracker.Phase, CGFloat, TimeInterval) -> Void)?

    var titlebarHeight: CGFloat = Metrics.titlebarHeight {
        didSet { if oldValue != titlebarHeight { needsLayout = true } }
    }

    var side: SidebarSide = .left {
        didSet {
            guard oldValue != side else { return }
            backButton.setSymbol(side == .left ? "arrow.left" : "arrow.right")
            needsLayout = true
        }
    }

    private(set) var selectedMode: SidebarDrawerMode = .threads
    private let tiles: [SidebarDrawerRailTile]
    private let backButton = SidebarIconButton(symbol: "arrow.left", pointSize: { Metrics.iconSize }, label: Strings.drawerBack)
    private let separator = CALayer()
    private var swipeTracker = ProfileSwipeTracker()
    private var swiping = false

    override init(frame: NSRect) {
        tiles = SidebarDrawerMode.allCases.map { SidebarDrawerRailTile(mode: $0) }
        super.init(frame: frame)
        wantsLayer = true
        for tile in tiles {
            tile.onPress = { [weak self] mode in self?.onSelectMode?(mode) }
            addSubview(tile)
        }
        backButton.setAccessibilityIdentifier("cmux.sidebar.drawer.back")
        backButton.onPress = { [weak self] in self?.onClose?() }
        addSubview(backButton)
        separator.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(separator)
        setAccessibilityElement(true)
        setAccessibilityRole(.tabGroup)
        setAccessibilityLabel(Strings.drawerOpen)
        configure(selected: .threads, content: SidebarDrawerContent())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var wantsUpdateLayer: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(selected: SidebarDrawerMode, content: SidebarDrawerContent) {
        selectedMode = selected
        for tile in tiles {
            tile.configure(selected: tile.mode == selected, badge: content.badgeCount(for: tile.mode))
        }
        needsLayout = true
    }

    override func updateLayer() {
        performWithTheme {
            separator.backgroundColor = Palette.separator.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let b = bounds
        let tileWidth = max(44, b.width - Metrics.space2 * 2)
        let tileHeight: CGFloat = 54
        let gap = Metrics.space2
        var y = titlebarHeight + Metrics.space3
        for tile in tiles {
            tile.frame = NSRect(x: ((b.width - tileWidth) / 2).rounded(), y: y, width: tileWidth, height: tileHeight)
            y += tileHeight + gap
        }
        let backSide = SidebarStyle.searchHeight
        backButton.frame = NSRect(x: ((b.width - backSide) / 2).rounded(),
                                  y: max(y + Metrics.space2, b.height - SidebarStyle.bottomInset - backSide),
                                  width: backSide, height: backSide)
        let lineWidth = Metrics.lineWidth(Metrics.dividerThickness)
        separator.frame = CGRect(x: side == .left ? b.width - lineWidth : 0, y: 0, width: lineWidth, height: b.height)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let onHorizontalScroll, event.hasPreciseScrollingDeltas,
              let phase = Self.phase(of: event) else {
            return super.scrollWheel(with: event)
        }
        _ = swipeTracker.feed(deltaX: Double(event.scrollingDeltaX), deltaY: Double(event.scrollingDeltaY), phase: phase)
        if phase == .ended || phase == .momentum {
            if swiping { onHorizontalScroll(.ended, 0, event.timestamp) }
            swiping = false
        } else if swipeTracker.isHorizontal {
            onHorizontalScroll(swiping ? .changed : .began, event.scrollingDeltaX, event.timestamp)
            swiping = true
            return
        }
        super.scrollWheel(with: event)
    }

    private static func phase(of event: NSEvent) -> ProfileSwipeTracker.Phase? {
        if !event.momentumPhase.isEmpty { return .momentum }
        if event.phase.contains(.began) { return .began }
        if event.phase.contains(.changed) { return .changed }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) { return .ended }
        return nil
    }
}

/// One icon-and-label mode tile in ``SidebarDrawerRailView``.
private final class SidebarDrawerRailTile: NSView {
    let mode: SidebarDrawerMode
    var onPress: ((SidebarDrawerMode) -> Void)?

    private let iconView = DecorativeImageView()
    private let titleLabel = ChromeLabel(labelWithString: "")
    private let badgeLabel = ChromeLabel(labelWithString: "")
    private let badgeLayer = CALayer()
    private var selected = false
    private var badgeCount = 0
    private var isHovered = false { didSet { if oldValue != isHovered { needsDisplay = true } } }
    private var isPressed = false { didSet { if oldValue != isPressed { needsDisplay = true } } }
    private var pointerHover: PointerHover?

    init(mode: SidebarDrawerMode) {
        self.mode = mode
        super.init(frame: .zero)
        wantsLayer = true
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.stringValue = mode.title
        badgeLabel.alignment = .center
        badgeLayer.cornerRadius = 4
        badgeLayer.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
        layer?.addSublayer(badgeLayer)
        [iconView, titleLabel, badgeLabel].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityIdentifier("cmux.sidebar.drawer.mode.\(mode.rawValue)")
        pointerHover = PointerHover(self) { [weak self] hovering in self?.isHovered = hovering }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var wantsUpdateLayer: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(selected: Bool, badge: Int) {
        self.selected = selected
        badgeCount = badge
        let symbolName = selected ? mode.activeSymbol : mode.symbol
        iconView.image = NSImage.icon(symbol: symbolName, size: 18)
        badgeLabel.stringValue = badge > 99 ? "99+" : (badge > 0 ? String(badge) : "")
        badgeLabel.isHidden = badge <= 0
        badgeLayer.isHidden = badge <= 0
        setAccessibilityLabel(badge > 0 ? "\(mode.title), \(badge)" : mode.title)
        setAccessibilityValue(selected ? 1 : 0)
        needsLayout = true
        needsDisplay = true
    }

    override func updateLayer() {
        performWithTheme {
            layer?.cornerRadius = SidebarStyle.railTileCornerRadius
            layer?.cornerCurve = .continuous
            if selected {
                layer?.backgroundColor = Palette.selectionFill.cgColor
            } else if isPressed {
                layer?.backgroundColor = Palette.selectionFill.cgColor
            } else if isHovered {
                layer?.backgroundColor = Palette.hoverFill.cgColor
            } else {
                layer?.backgroundColor = nil
            }
            let ink = selected ? Palette.textPrimary : (isHovered ? Palette.textPrimary : Palette.textSecondary)
            iconView.contentTintColor = ink
            titleLabel.textColor = ink
            badgeLayer.backgroundColor = Palette.attention.withAlphaComponent(0.18).cgColor
            badgeLabel.textColor = Palette.attention
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let b = bounds
        titleLabel.font = NSFont.systemFont(ofSize: TypeScale.caption, weight: TypeScale.emphasis)
        badgeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: TypeScale.caption, weight: TypeScale.emphasis)
        let iconSide: CGFloat = 20
        let labelHeight = ceil(titleLabel.font?.boundingRectForFont.height ?? 12)
        let totalHeight = iconSide + Metrics.space1 + labelHeight
        let startY = ((b.height - totalHeight) / 2).rounded()
        iconView.frame = NSRect(x: ((b.width - iconSide) / 2).rounded(), y: startY, width: iconSide, height: iconSide)
        titleLabel.frame = NSRect(x: 2, y: startY + iconSide + Metrics.space1, width: max(0, b.width - 4), height: labelHeight)
        if badgeCount > 0 {
            let textWidth = ceil(badgeLabel.naturalSize.width)
            let badgeW = max(16, textWidth + 6)
            let badgeH: CGFloat = 14
            let badgeRect = NSRect(x: b.width - badgeW - 3, y: 4, width: badgeW, height: badgeH)
            badgeLayer.frame = badgeRect
            badgeLabel.frame = NSRect(x: badgeRect.minX, y: badgeRect.minY + 1, width: badgeW, height: badgeH - 1)
        }
    }

    override func mouseDown(with event: NSEvent) { isPressed = true }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        guard wasPressed, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onPress?(mode)
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?(mode)
        return true
    }
}
